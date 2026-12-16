import XCTest
@testable import NewsBar

private let rsdRunID = UUID(uuidString: "00000000-0000-4000-8000-000000000007")!
private let rsdEpoch = 7
private let rsdQuote1 = "第一句足够长的原句内容在这里。"
private let rsdQuote2 = "第二句足够长的原句内容在这里。"

private func rsdIntent(question: String = "测试问题") -> ReaderAutoSearchIntent {
    ReaderAutoSearchIntent(
        query: question,
        route: .web,
        localOnlyReason: nil,
        recency: .month,
        isEncyclopedic: false,
        hasStrictTimeWindow: false,
        isComparison: false,
        models: [],
        comparisonSides: [],
        kind: .event
    )
}

private func rsdSource(index: Int = 1, host: String = "delivery.example") -> AISearchSource {
    let quote = index == 1 ? rsdQuote1 : rsdQuote2
    return AISearchSource(
        index: index,
        url: "https://\(host)/story/\(index)",
        title: "测试来源 \(index)",
        text: quote + String(repeating: " 补充说明。", count: 20)
    )
}

private func rsdSnapshot(
    sources: [AISearchSource],
    visible: [Int: String]? = nil,
    question: String = "测试问题",
    epoch: Int = rsdEpoch
) -> ReaderAutoSearchEvidenceSnapshot {
    let visibleMap = visible ?? Dictionary(uniqueKeysWithValues: sources.map {
        ($0.index, $0.index == 1 ? rsdQuote1 : rsdQuote2)
    })
    return ReaderAutoSearchEvidenceSnapshot(
        question: question,
        originalQuery: question,
        intent: rsdIntent(question: question),
        sources: sources,
        candidateCount: sources.count,
        readCount: sources.count,
        authorizationEpoch: epoch,
        createdAt: Date(timeIntervalSince1970: 2_000_000_000),
        model: "test-model",
        thinking: .medium,
        visibleEvidence: visibleMap
    )
}

private func rsdPoint(
    id: Int = 1,
    text: String = "已验证的完整句子回答。",
    index: Int = 1,
    quote: String = rsdQuote1
) -> ReaderAutoSearchSummary.Point {
    ReaderAutoSearchSummary.Point(
        id: id,
        text: text,
        evidence: [index],
        quotes: [quote],
        support: .direct
    )
}

private func rsdSummary(
    points: [ReaderAutoSearchSummary.Point],
    sources: [AISearchSource],
    question: String = "测试问题"
) -> ReaderAutoSearchSummary {
    ReaderAutoSearchSummary(
        question: question,
        kind: .event,
        points: points,
        sources: sources,
        conflicts: [],
        notes: [],
        basis: .externalLimited,
        candidateCount: sources.count,
        readCount: sources.count,
        model: "test-model",
        thinking: .medium,
        generatedAt: Date(timeIntervalSince1970: 2_000_000_000),
        truncated: false
    )
}

private func rsdBatch(revision: Int = 1) -> ReaderAutoSearchCandidateBatch {
    let hit = SearchHit(
        url: "https://delivery.example/candidate",
        title: "候选标题",
        snippet: "候选摘要",
        provider: .tavily,
        providerRank: 1
    )
    let candidate = QuickSearchWebCandidate(
        hit: hit,
        relevance: 0.9,
        isOnTopic: true,
        tier: .industry,
        isExternalNew: true,
        duplicateOf: nil
    )
    return ReaderAutoSearchCandidateBatch(
        revision: revision,
        query: "测试问题",
        candidates: [candidate],
        providers: [.tavily],
        queryCount: 1,
        dispatchCount: 1,
        failovers: 0,
        failures: [],
        isFinal: false
    )
}

private func rsdCompletion(producedSummary: Bool) -> ReaderAutoSearchCompletion {
    var diagnostics = ReaderAutoSearchDiagnostics()
    diagnostics.summaryOutcome = producedSummary ? .success : .noEvidence
    return ReaderAutoSearchCompletion(
        searchedWeb: true,
        producedSummary: producedSummary,
        diagnostics: diagnostics
    )
}

private func rsdDelivery(
    seq: UInt64,
    revision: Int,
    kind: ReaderSearchDelivery.Kind,
    runID: UUID = rsdRunID,
    epoch: Int = rsdEpoch
) -> ReaderSearchDelivery {
    ReaderSearchDelivery(
        runID: runID,
        authorizationEpoch: epoch,
        seq: seq,
        revision: revision,
        kind: kind
    )
}

final class ReaderSearchDeliveryTests: XCTestCase {
    func testNormalTrajectoryFreezesAndPublishesVerifiedCompleteAnswer() {
        let source1 = rsdSource(index: 1)
        let source2 = rsdSource(index: 2)
        let v1 = rsdSnapshot(sources: [source1])
        let v2 = rsdSnapshot(sources: [source1, source2])
        let point = rsdPoint(id: 1, index: 2, quote: rsdQuote2)
        let summary = rsdSummary(points: [point], sources: [source1, source2])
        var validator = ReaderSearchDeliveryValidator(
            runID: rsdRunID,
            authorizationEpoch: rsdEpoch
        )

        let frames: [ReaderSearchDelivery] = [
            rsdDelivery(seq: 1, revision: 1, kind: .evidenceReplaced(v1)),
            rsdDelivery(seq: 2, revision: 1, kind: .candidatePatch(rsdBatch())),
            rsdDelivery(seq: 3, revision: 2, kind: .evidenceReplaced(v2)),
            rsdDelivery(seq: 4, revision: 2, kind: .evidenceFrozen),
            rsdDelivery(seq: 5, revision: 2, kind: .verifiedUnit(point)),
            rsdDelivery(seq: 6, revision: 2, kind: .complete(summary)),
            rsdDelivery(seq: 7, revision: 2, kind: .ended(.completed(rsdCompletion(producedSummary: true)))),
        ]
        for frame in frames {
            XCTAssertEqual(validator.receive(frame), .accepted)
        }
        XCTAssertEqual(validator.verifiedPoints, [point])
        XCTAssertEqual(validator.completedSummary, summary)
        XCTAssertEqual(validator.frozenRevision, 2)
        XCTAssertTrue(validator.isTerminal)
        XCTAssertNil(validator.protocolError)
        XCTAssertEqual(validator.frozenSnapshot?.visibleEvidence?[2], rsdQuote2)

        // Terminal state drops late frames instead of publishing again.
        let late = rsdDelivery(
            seq: 8,
            revision: 2,
            kind: .complete(rsdSummary(points: [rsdPoint(index: 1, quote: rsdQuote1)], sources: [source1]))
        )
        XCTAssertEqual(validator.receive(late), .ignored)
        XCTAssertEqual(validator.completedSummary, summary)
    }

    func testOldRunWrongEpochAndExactReplayAreDropped() {
        let v1 = rsdSnapshot(sources: [rsdSource(index: 1)])
        var validator = ReaderSearchDeliveryValidator(
            runID: rsdRunID,
            authorizationEpoch: rsdEpoch
        )
        XCTAssertEqual(
            validator.receive(rsdDelivery(
                seq: 1,
                revision: 1,
                kind: .evidenceReplaced(v1),
                runID: UUID()
            )),
            .ignored
        )
        XCTAssertEqual(
            validator.receive(rsdDelivery(
                seq: 1,
                revision: 1,
                kind: .evidenceReplaced(v1),
                epoch: rsdEpoch + 1
            )),
            .ignored
        )
        XCTAssertEqual(
            validator.receive(rsdDelivery(seq: 1, revision: 1, kind: .evidenceReplaced(v1))),
            .accepted
        )
        XCTAssertEqual(
            validator.receive(rsdDelivery(seq: 1, revision: 1, kind: .evidenceReplaced(v1))),
            .ignored
        )
        // Same sequence with a different frame is a protocol error.
        XCTAssertEqual(
            validator.receive(rsdDelivery(
                seq: 1,
                revision: 1,
                kind: .candidatePatch(rsdBatch())
            )),
            .rejected(.duplicateSequence)
        )
    }

    func testGapAndOutOfOrderRevisionTerminateAndClearDisplayedPrefix() {
        let source1 = rsdSource(index: 1)
        let v1 = rsdSnapshot(sources: [source1])
        var validator = ReaderSearchDeliveryValidator(
            runID: rsdRunID,
            authorizationEpoch: rsdEpoch
        )
        XCTAssertEqual(validator.receive(rsdDelivery(seq: 1, revision: 1, kind: .evidenceReplaced(v1))), .accepted)
        XCTAssertEqual(validator.receive(rsdDelivery(seq: 1, revision: 1, kind: .evidenceReplaced(v1))), .ignored)
        XCTAssertEqual(
            validator.receive(rsdDelivery(seq: 3, revision: 1, kind: .evidenceFrozen)),
            .rejected(.sequenceGap(expected: 2, actual: 3))
        )
        XCTAssertEqual(validator.visibleSnapshot, nil)
        XCTAssertEqual(validator.verifiedPoints, [])

        // A newer snapshot may not replace the same source with a different page.
        var second = ReaderSearchDeliveryValidator(runID: rsdRunID, authorizationEpoch: rsdEpoch)
        XCTAssertEqual(second.receive(rsdDelivery(seq: 1, revision: 1, kind: .evidenceReplaced(v1))), .accepted)
        let replaced = rsdSnapshot(sources: [rsdSource(index: 1, host: "other.example")])
        XCTAssertEqual(
            second.receive(rsdDelivery(seq: 2, revision: 2, kind: .evidenceReplaced(replaced))),
            .rejected(.sourceReplaced)
        )

        var descending = ReaderSearchDeliveryValidator(runID: rsdRunID, authorizationEpoch: rsdEpoch)
        XCTAssertEqual(descending.receive(rsdDelivery(seq: 1, revision: 1, kind: .evidenceReplaced(v1))), .accepted)
        XCTAssertEqual(
            descending.receive(rsdDelivery(seq: 2, revision: 1, kind: .evidenceReplaced(v1))),
            .rejected(.outOfOrderRevision)
        )
    }

    func testPublicationRequiresFrozenEvidenceAndCannotChangePrefixOrSources() {
        let source1 = rsdSource(index: 1)
        let v1 = rsdSnapshot(sources: [source1])
        let point = rsdPoint(index: 1, quote: rsdQuote1)
        let summary = rsdSummary(points: [point], sources: [source1])
        let frozenFrames: [ReaderSearchDelivery] = [
            rsdDelivery(seq: 1, revision: 1, kind: .evidenceReplaced(v1)),
            rsdDelivery(seq: 2, revision: 1, kind: .evidenceFrozen),
        ]

        var unfrozen = ReaderSearchDeliveryValidator(runID: rsdRunID, authorizationEpoch: rsdEpoch)
        XCTAssertEqual(
            unfrozen.receive(rsdDelivery(seq: 1, revision: 1, kind: .evidenceReplaced(v1))),
            .accepted
        )
        XCTAssertEqual(
            unfrozen.receive(rsdDelivery(seq: 2, revision: 1, kind: .verifiedUnit(point))),
            .rejected(.unfrozenPublication)
        )

        var frozenPatch = ReaderSearchDeliveryValidator(runID: rsdRunID, authorizationEpoch: rsdEpoch)
        for frame in frozenFrames {
            XCTAssertEqual(frozenPatch.receive(frame), .accepted)
        }
        XCTAssertEqual(
            frozenPatch.receive(rsdDelivery(seq: 3, revision: 1, kind: .candidatePatch(rsdBatch()))),
            .rejected(.frozenEvidenceChanged)
        )

        var prefix = ReaderSearchDeliveryValidator(runID: rsdRunID, authorizationEpoch: rsdEpoch)
        for frame in frozenFrames {
            XCTAssertEqual(prefix.receive(frame), .accepted)
        }
        XCTAssertEqual(
            prefix.receive(rsdDelivery(seq: 3, revision: 1, kind: .verifiedUnit(point))),
            .accepted
        )
        let changed = rsdSummary(
            points: [rsdPoint(id: point.id, text: "被改写的末帧完整句子。", index: 1, quote: rsdQuote1)],
            sources: [source1]
        )
        XCTAssertEqual(
            prefix.receive(rsdDelivery(seq: 4, revision: 1, kind: .complete(changed))),
            .rejected(.invalidPrefix)
        )
        XCTAssertEqual(prefix.verifiedPoints, [])

        var duplicate = ReaderSearchDeliveryValidator(runID: rsdRunID, authorizationEpoch: rsdEpoch)
        for frame in frozenFrames {
            XCTAssertEqual(duplicate.receive(frame), .accepted)
        }
        XCTAssertEqual(
            duplicate.receive(rsdDelivery(seq: 3, revision: 1, kind: .complete(summary))),
            .accepted
        )
        XCTAssertEqual(
            duplicate.receive(rsdDelivery(seq: 4, revision: 1, kind: .complete(summary))),
            .rejected(.afterComplete)
        )
    }

    func testSuccessWithoutCompletionAndInvalidationClearsOutput() {
        let source1 = rsdSource(index: 1)
        let v1 = rsdSnapshot(sources: [source1])
        var missing = ReaderSearchDeliveryValidator(runID: rsdRunID, authorizationEpoch: rsdEpoch)
        XCTAssertEqual(missing.receive(rsdDelivery(seq: 1, revision: 1, kind: .evidenceReplaced(v1))), .accepted)
        XCTAssertEqual(missing.receive(rsdDelivery(seq: 2, revision: 1, kind: .evidenceFrozen)), .accepted)
        XCTAssertEqual(
            missing.receive(rsdDelivery(
                seq: 3,
                revision: 1,
                kind: .ended(.completed(rsdCompletion(producedSummary: true)))
            )),
            .rejected(.invalidTerminal)
        )

        var revoked = ReaderSearchDeliveryValidator(runID: rsdRunID, authorizationEpoch: rsdEpoch)
        let point = rsdPoint(index: 1, quote: rsdQuote1)
        let summary = rsdSummary(points: [point], sources: [source1])
        for frame in [
            rsdDelivery(seq: 1, revision: 1, kind: .evidenceReplaced(v1)),
            rsdDelivery(seq: 2, revision: 1, kind: .evidenceFrozen),
            rsdDelivery(seq: 3, revision: 1, kind: .verifiedUnit(point)),
        ] {
            XCTAssertEqual(revoked.receive(frame), .accepted)
        }
        XCTAssertEqual(revoked.verifiedPoints, [point])
        revoked.invalidate()
        XCTAssertTrue(revoked.isInvalidated)
        XCTAssertEqual(revoked.verifiedPoints, [])
        XCTAssertEqual(revoked.frozenSnapshot, nil)
        XCTAssertEqual(
            revoked.receive(rsdDelivery(seq: 4, revision: 1, kind: .complete(summary))),
            .ignored
        )
    }
}
