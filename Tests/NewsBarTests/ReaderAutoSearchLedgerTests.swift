import XCTest
@testable import NewsBar

private let rlQuote = "iPhone 17 上市首周销量同比增长 18%，换机需求是主要推动因素。"
private let rlLongBody = rlQuote + String(repeating: " 补充说明。", count: 120)

private final class RLLocked<Value>: @unchecked Sendable {
    private let lock = NSLock()
    private var value: Value

    init(_ value: Value) { self.value = value }

    func with<T>(_ body: (inout Value) -> T) -> T {
        lock.lock()
        defer { lock.unlock() }
        return body(&value)
    }

    var current: Value { with { $0 } }
}

private func rlIntent(_ question: String = "iPhone 17 销量") -> ReaderAutoSearchIntent {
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

private func rlHit(
    _ index: Int,
    domain: String? = nil,
    title: String? = nil,
    snippet: String? = nil
) -> SearchHit {
    SearchHit(
        url: "https://\(domain ?? "ledger\(index).example")/story/\(index)",
        title: title ?? "iPhone 17 销量周报 \(index)",
        snippet: snippet ?? "iPhone 17 销量 数据 \(index)",
        provider: .tavily,
        providerRank: index
    )
}

private func rlDocument(_ hit: SearchHit, text: String = rlLongBody) -> PageReadOutcome {
    .document(ResearchDocument(
        url: hit.url,
        title: hit.title,
        text: text,
        source: .direct
    ))
}

private func rlPlan() -> EvidenceQueryPlan {
    EvidenceQueryPlan(
        queries: [
            EvidenceQuery(text: "iPhone 17 销量", recency: .month, role: .original),
            EvidenceQuery(text: "iPhone 17 销量 更多", recency: .month, role: .clause),
        ],
        recency: .month
    )
}

private let rlNow = Date(timeIntervalSince1970: 2_000_000_000)

final class ReaderAutoSearchLedgerTests: XCTestCase {
    func testAggregatorKeepsReceivedHitsWhenSecondBatchIsEmpty() async {
        let calls = RLLocked(0)
        let result = await ReaderAutoSearchAggregator.aggregate(
            plan: EvidenceQueryPlan(
                queries: [
                    EvidenceQuery(text: "iPhone 17 销量", recency: .month, role: .original),
                    EvidenceQuery(text: "iPhone 17 价格", recency: .month, role: .clause),
                ],
                recency: .month
            ),
            intent: rlIntent(),
            language: .zh,
            settings: ReaderAutoSearchSearchSettings(enabledProviders: [.tavily]),
            localURLs: [],
            search: { _, _, ticket in
                let call = calls.with { value -> Int in
                    value += 1
                    return value
                }
                _ = ticket.consume()
                if call == 1 {
                    return SearchBatch(
                        hits: [
                            SearchHit(
                                url: "https://other.example/story",
                                title: "其他主题",
                                snippet: "完全无关",
                                provider: .tavily,
                                providerRank: 1
                            ),
                        ],
                        providers: [.tavily],
                        attempts: 1,
                        failovers: 0,
                        fetchedAt: rlNow
                    )
                }
                return SearchBatch(
                    hits: [],
                    providers: [.tavily],
                    attempts: 1,
                    failovers: 0,
                    fetchedAt: rlNow
                )
            },
            ticket: SearchAttemptTicket(limit: 6),
            limits: .standard,
            deadline: rlNow.addingTimeInterval(15),
            now: { rlNow },
            isAllowed: { true },
            onUpdate: { _ in }
        )
        XCTAssertTrue(result.receivedHits)
        XCTAssertTrue(result.candidates.isEmpty)
        XCTAssertTrue(result.anySucceeded)
        XCTAssertEqual(result.dispatchCount, 2)
    }

    func testSupplementSearchSharesOriginalTicketPlanAndRemainingSlots() async {
        let calls = RLLocked(0)
        let ticket = SearchAttemptTicket(limit: 6)
        let ledger = ReaderAutoSearchSearchLedger(
            plan: rlPlan(),
            intent: rlIntent(),
            language: .zh,
            settings: ReaderAutoSearchSearchSettings(enabledProviders: [.tavily]),
            localURLs: [],
            search: { _, configuration, ticket in
                XCTAssertEqual(configuration.enabled, Set([SearchProviderID.tavily]))
                let call = calls.with { value -> Int in
                    value += 1
                    return value
                }
                _ = ticket.consume()
                if call == 1 {
                    return SearchBatch(
                        hits: [rlHit(1, domain: "one.example"), rlHit(2, domain: "two.example")],
                        providers: [.tavily],
                        attempts: 1,
                        failovers: 0,
                        fetchedAt: rlNow
                    )
                }
                return SearchBatch(
                    hits: [],
                    providers: [.tavily],
                    attempts: 1,
                    failovers: 0,
                    fetchedAt: rlNow
                )
            },
            ticket: ticket,
            limits: .standard,
            deadline: rlNow.addingTimeInterval(15),
            now: { rlNow },
            isAllowed: { true }
        )
        let initial = await ledger.runInitial(onUpdate: { _ in })
        XCTAssertEqual(initial.candidates.count, 2)
        XCTAssertEqual(initial.dispatchCount, 1)
        XCTAssertEqual(ticket.used, 1)
        let pending = await ledger.pendingQuerySlots()
        XCTAssertEqual(pending.map(\.id), ["Q2"])

        let supplement = await ledger.supplementSearch(
            query: EvidenceQuery(text: "iPhone 17 销量 更多", recency: .month, role: .clause),
            provider: .tavily
        )
        guard case .completed = supplement else {
            return XCTFail("planned supplement should run on the same ticket")
        }
        XCTAssertEqual(calls.current, 2)
        XCTAssertEqual(ticket.used, 2)
        let stats = await ledger.stats()
        XCTAssertEqual(stats.dispatchCount, 2)
        XCTAssertEqual(stats.queries.count, 2)
        XCTAssertEqual(stats.remainingQuerySlots, 1)
        XCTAssertEqual(stats.remainingSearchDispatches, 4)
        let pendingAfter = await ledger.pendingQuerySlots()
        XCTAssertEqual(pendingAfter.count, 0)

        let repeated = await ledger.supplementSearch(
            query: EvidenceQuery(text: "iPhone 17 销量 更多", recency: .month, role: .clause),
            provider: .tavily
        )
        XCTAssertEqual(repeated, .denied(.queryNotPlanned))
        XCTAssertEqual(calls.current, 2, "a consumed plan slot cannot be replayed")
    }

    func testResearchPlannerPreplansExpansionAndReservesFollowupSlot() {
        let intent = rlIntent("iPhone 17 销量")
        let base = EvidenceQueryPlan(
            queries: [
                EvidenceQuery(text: "iPhone 17 销量", recency: .month, role: .original),
            ],
            recency: .month
        )
        let full = ReaderAutoSearchResearchPlanner.plan(
            base: base,
            question: "iPhone 17 销量",
            intent: intent,
            language: .zh,
            maxQueries: 3
        )
        XCTAssertEqual(full.queries.map(\.role), [.original, .expansion, .followup])
        XCTAssertTrue(full.queries[1].text.hasPrefix("iPhone 17 销量 "))
        XCTAssertTrue(full.queries.allSatisfy { $0.recency == .month })

        let narrow = ReaderAutoSearchResearchPlanner.plan(
            base: base,
            question: "iPhone 17 销量",
            intent: intent,
            language: .zh,
            maxQueries: 2
        )
        XCTAssertEqual(narrow.queries.map(\.role), [.original, .expansion])

        let withVariant = ReaderAutoSearchResearchPlanner.plan(
            base: EvidenceQueryPlan(
                queries: [
                    EvidenceQuery(text: "iPhone 17 销量", recency: .month, role: .original),
                    EvidenceQuery(text: "iPhone 17 价格", recency: .month, role: .clause),
                ],
                recency: .month
            ),
            question: "iPhone 17 销量",
            intent: intent,
            language: .zh,
            maxQueries: 3
        )
        XCTAssertEqual(withVariant.queries.map(\.role), [.original, .expansion, .clause])
        XCTAssertEqual(withVariant.queries[2].text, "iPhone 17 价格")
    }

    func testInitialAggregationRunsExpansionEvenWithoutGapAndLeavesFollowupPending() async {
        let calls = RLLocked(0)
        let ticket = SearchAttemptTicket(limit: 6)
        let ledger = ReaderAutoSearchSearchLedger(
            plan: EvidenceQueryPlan(
                queries: [
                    EvidenceQuery(text: "iPhone 17 销量", recency: .month, role: .original),
                    EvidenceQuery(text: "iPhone 17 销量 原因 影响 进展", recency: .month, role: .expansion),
                    EvidenceQuery(text: "iPhone 17 销量 最新 进展 分析", recency: .month, role: .followup),
                ],
                recency: .month
            ),
            intent: rlIntent(),
            language: .zh,
            settings: ReaderAutoSearchSearchSettings(enabledProviders: [.tavily]),
            localURLs: [],
            search: { _, _, ticket in
                let call = calls.with { value -> Int in
                    value += 1
                    return value
                }
                _ = ticket.consume()
                if call == 1 {
                    return SearchBatch(
                        hits: [rlHit(1, domain: "one.example"), rlHit(2, domain: "two.example")],
                        providers: [.tavily],
                        attempts: 1,
                        failovers: 0,
                        fetchedAt: rlNow
                    )
                }
                return SearchBatch(
                    hits: [],
                    providers: [.tavily],
                    attempts: 1,
                    failovers: 0,
                    fetchedAt: rlNow
                )
            },
            ticket: ticket,
            limits: .standard,
            deadline: rlNow.addingTimeInterval(15),
            now: { rlNow },
            isAllowed: { true }
        )
        let initial = await ledger.runInitial(onUpdate: { _ in })
        XCTAssertEqual(calls.current, 2)
        XCTAssertEqual(initial.queries.map(\.role), [.original, .expansion])
        let pending = await ledger.pendingQuerySlots()
        XCTAssertEqual(pending.map(\.id), ["Q3"])
        XCTAssertEqual(pending.first?.query.role, .followup)
    }

    func testSupplementSearchDoesNotGrowPastSearchBudgetOrProviderAllowList() async {
        let calls = RLLocked(0)
        let ticket = SearchAttemptTicket(limit: 6)
        let ledger = ReaderAutoSearchSearchLedger(
            plan: rlPlan(),
            intent: rlIntent(),
            language: .zh,
            settings: ReaderAutoSearchSearchSettings(enabledProviders: [.tavily]),
            localURLs: [],
            search: { _, _, ticket in
                calls.with { $0 += 1 }
                _ = ticket.consume()
                return SearchBatch(
                    hits: [rlHit(1, domain: "one.example"), rlHit(2, domain: "two.example")],
                    providers: [.tavily],
                    attempts: 1,
                    failovers: 0,
                    fetchedAt: rlNow
                )
            },
            ticket: ticket,
            limits: ReaderAutoSearchLimits(maxSearchDispatches: 1),
            deadline: rlNow.addingTimeInterval(15),
            now: { rlNow },
            isAllowed: { true }
        )
        _ = await ledger.runInitial(onUpdate: { _ in })
        XCTAssertEqual(calls.current, 1)
        let denied = await ledger.supplementSearch(
            query: EvidenceQuery(text: "iPhone 17 销量 更多", recency: .month, role: .clause),
            provider: .tavily
        )
        XCTAssertEqual(denied, .denied(.searchBudget))
        XCTAssertEqual(calls.current, 1)

        let otherTicket = SearchAttemptTicket(limit: 6)
        let secondLedger = ReaderAutoSearchSearchLedger(
            plan: rlPlan(),
            intent: rlIntent(),
            language: .zh,
            settings: ReaderAutoSearchSearchSettings(enabledProviders: [.tavily]),
            localURLs: [],
            search: { _, _, ticket in
                _ = ticket.consume()
                return SearchBatch(
                    hits: [rlHit(1, domain: "one.example"), rlHit(2, domain: "two.example")],
                    providers: [.tavily],
                    attempts: 1,
                    failovers: 0,
                    fetchedAt: rlNow
                )
            },
            ticket: otherTicket,
            limits: .standard,
            deadline: rlNow.addingTimeInterval(15),
            now: { rlNow },
            isAllowed: { true }
        )
        _ = await secondLedger.runInitial(onUpdate: { _ in })
        let providerDenied = await secondLedger.supplementSearch(
            query: EvidenceQuery(text: "iPhone 17 销量 更多", recency: .month, role: .clause),
            provider: .brave
        )
        XCTAssertEqual(providerDenied, .denied(.providerUnavailable))
        XCTAssertEqual(otherTicket.used, 1)
    }

    func testReadLedgerInitialBatchStopsAtThreeAndSupplementAllowsOneExtraPage() async {
        let reads = RLLocked(0)
        let ledger = ReaderAutoSearchReadLedger(
            limits: .standard,
            deadline: rlNow.addingTimeInterval(15),
            now: { rlNow },
            isAllowed: { true }
        )
        let candidates = (1...5).map { rlHit($0) }
        let result = await ReaderAutoSearchPageReader.read(
            candidates: Array(candidates.prefix(4)),
            read: { hit in
                reads.with { $0 += 1 }
                return rlDocument(hit)
            },
            ledger: ledger,
            onDispatch: { _, _ in }
        )
        XCTAssertEqual(result.successes, 3)
        XCTAssertEqual(result.dispatches, 3)
        XCTAssertEqual(result.pages.count, 3)

        let statsBefore = await ledger.stats()
        XCTAssertEqual(statsBefore.remainingSuccesses, 0)
        XCTAssertEqual(statsBefore.remainingSupplementSuccesses, 1)

        let supplement = await ledger.readCandidate(
            candidates[3],
            read: { hit in
                reads.with { $0 += 1 }
                return rlDocument(hit)
            }
        )
        guard case .completed(let read) = supplement else {
            return XCTFail("one bounded supplement read must remain after the initial three pages")
        }
        XCTAssertEqual(read.successes, 4)
        XCTAssertEqual(reads.current, 4)

        let extra = await ledger.readCandidate(
            candidates[4],
            read: { hit in
                reads.with { $0 += 1 }
                return rlDocument(hit)
            }
        )
        XCTAssertEqual(extra, .denied(.readBudget))
        XCTAssertEqual(reads.current, 4)
        let stats = await ledger.stats()
        XCTAssertEqual(stats.dispatches, 4)
        XCTAssertEqual(stats.successes, 4)
        XCTAssertEqual(stats.remainingSuccesses, 0)
        XCTAssertEqual(stats.remainingSupplementSuccesses, 0)
    }

    func testReadSuccessAt200To399StillSpendsSuccessBudget() async {
        let reads = RLLocked(0)
        let shortBody = String(String(repeating: "iPhone 17 销量数据说明。", count: 20).prefix(250))
        let ledger = ReaderAutoSearchReadLedger(
            limits: ReaderAutoSearchLimits(targetReadPages: 1, maxReadDispatches: 2),
            deadline: rlNow.addingTimeInterval(15),
            now: { rlNow },
            isAllowed: { true }
        )
        let first = await ledger.readBatch(
            candidates: [rlHit(1)],
            read: { hit in
                reads.with { $0 += 1 }
                return rlDocument(hit, text: shortBody)
            },
            onDispatch: { _, _ in }
        )
        XCTAssertEqual(first.successes, 1)
        XCTAssertEqual(first.pages.count, 1)
        guard case .read(let characters) = first.statuses.first ?? .skipped else {
            return XCTFail("body >= 200 is a successful read even below the 400 adoption floor")
        }
        XCTAssertGreaterThanOrEqual(characters, 200)
        XCTAssertLessThan(characters, 400)

        let second = await ledger.readCandidate(
            rlHit(2),
            read: { hit in
                reads.with { $0 += 1 }
                return rlDocument(hit)
            }
        )
        guard case .completed(let supplement) = second else {
            return XCTFail("the one bounded supplement success slot is separate from the initial target")
        }
        XCTAssertEqual(supplement.successes, 2)
        XCTAssertEqual(reads.current, 2)
        let stats = await ledger.stats()
        XCTAssertEqual(stats.successes, 2)
        XCTAssertEqual(stats.remainingSuccesses, 0)
        XCTAssertEqual(stats.remainingSupplementSuccesses, 0)
        XCTAssertEqual(stats.remainingDispatches, 0)
    }

    func testLateReadDocumentAfterRevocationIsRejected() async {
        let allowed = RLLocked(true)
        let reads = RLLocked(0)
        let ledger = ReaderAutoSearchReadLedger(
            limits: .standard,
            deadline: rlNow.addingTimeInterval(15),
            now: { rlNow },
            isAllowed: { allowed.current }
        )
        let result = await ledger.readBatch(
            candidates: [rlHit(1)],
            read: { hit in
                reads.with { $0 += 1 }
                allowed.with { $0 = false }
                return rlDocument(hit)
            },
            onDispatch: { _, _ in }
        )
        XCTAssertTrue(result.aborted)
        XCTAssertTrue(result.pages.isEmpty)
        XCTAssertEqual(result.dispatches, 1)
        XCTAssertEqual(reads.current, 1)

        let extra = await ledger.readCandidate(
            rlHit(2),
            read: { hit in
                reads.with { $0 += 1 }
                return rlDocument(hit)
            }
        )
        XCTAssertEqual(extra, .denied(.stale))
        XCTAssertEqual(reads.current, 1)
    }

    func testCombinedSearchAndReadUsesSharedBudgetsAndRejectsWhenReadBudgetGone() async {
        let searchCalls = RLLocked(0)
        let readCalls = RLLocked(0)
        let ticket = SearchAttemptTicket(limit: 6)
        let searchLedger = ReaderAutoSearchSearchLedger(
            plan: rlPlan(),
            intent: rlIntent(),
            language: .zh,
            settings: ReaderAutoSearchSearchSettings(enabledProviders: [.tavily]),
            localURLs: [],
            search: { _, _, ticket in
                let call = searchCalls.with { value -> Int in
                    value += 1
                    return value
                }
                _ = ticket.consume()
                if call == 1 {
                    return SearchBatch(
                        hits: [rlHit(1, domain: "one.example"), rlHit(2, domain: "two.example")],
                        providers: [.tavily],
                        attempts: 1,
                        failovers: 0,
                        fetchedAt: rlNow
                    )
                }
                return SearchBatch(
                    hits: [rlHit(3, domain: "three.example")],
                    providers: [.tavily],
                    attempts: 1,
                    failovers: 0,
                    fetchedAt: rlNow
                )
            },
            ticket: ticket,
            limits: .standard,
            deadline: rlNow.addingTimeInterval(15),
            now: { rlNow },
            isAllowed: { true }
        )
        _ = await searchLedger.runInitial(onUpdate: { _ in })
        let readLedger = ReaderAutoSearchReadLedger(
            limits: .standard,
            deadline: rlNow.addingTimeInterval(15),
            now: { rlNow },
            isAllowed: { true }
        )
        let preReader = ReaderAutoSearchPreReader(
            prefetch: { _ in nil },
            limits: .standard,
            deadline: rlNow.addingTimeInterval(15),
            now: { rlNow },
            isAllowed: { true }
        )
        let readHandler: ReaderAutoSearchPageReader.ReadHandler = { hit in
            readCalls.with { $0 += 1 }
            return rlDocument(hit)
        }
        let context = ReaderAutoSearchRunContext(
            runID: UUID(),
            authorizationEpoch: 1,
            limits: .standard,
            phaseDeadline: rlNow.addingTimeInterval(9),
            absoluteDeadline: rlNow.addingTimeInterval(15),
            gate: ReaderAutoSearchRunGate(),
            searchLedger: searchLedger,
            readLedger: readLedger,
            preReader: preReader,
            readHandler: readHandler,
            isAllowed: { true },
            invalidateClosure: {}
        )
        let initialSnapshot = await context.snapshot()
        XCTAssertEqual(initialSnapshot.pendingQueries.map(\.id), ["Q2"])
        XCTAssertEqual(initialSnapshot.candidates.count, 2)
        XCTAssertEqual(initialSnapshot.stage, .search)

        let combined = await context.supplementSearchAndRead(
            query: EvidenceQuery(text: "iPhone 17 销量 更多", recency: .month, role: .clause),
            provider: .tavily
        )
        guard case .completed(batch: _, added: let added) = combined.search,
              let readResult = combined.read,
              case .completed(let read) = readResult else {
            return XCTFail("both budgets remain, so one search and one paired read may run")
        }
        XCTAssertEqual(added.count, 1)
        XCTAssertEqual(searchCalls.current, 2)
        XCTAssertEqual(readCalls.current, 1)
        XCTAssertEqual(read.dispatches, 1)
        XCTAssertEqual(read.successes, 1)
        XCTAssertNotNil(read.source)
        XCTAssertEqual(ticket.used, 2)
        let after = await context.snapshot()
        XCTAssertEqual(after.read.dispatches, 1)
        XCTAssertEqual(after.read.remainingSuccesses, 2)
        XCTAssertTrue(after.pendingQueries.isEmpty)
    }

    func testCombinedSearchDoesNotStartWithoutRemainingReadBudget() async {
        let searchCalls = RLLocked(0)
        let ticket = SearchAttemptTicket(limit: 6)
        let searchLedger = ReaderAutoSearchSearchLedger(
            plan: rlPlan(),
            intent: rlIntent(),
            language: .zh,
            settings: ReaderAutoSearchSearchSettings(enabledProviders: [.tavily]),
            localURLs: [],
            search: { _, _, ticket in
                searchCalls.with { $0 += 1 }
                _ = ticket.consume()
                return SearchBatch(
                    hits: [rlHit(1, domain: "one.example"), rlHit(2, domain: "two.example")],
                    providers: [.tavily],
                    attempts: 1,
                    failovers: 0,
                    fetchedAt: rlNow
                )
            },
            ticket: ticket,
            limits: .standard,
            deadline: rlNow.addingTimeInterval(15),
            now: { rlNow },
            isAllowed: { true }
        )
        _ = await searchLedger.runInitial(onUpdate: { _ in })
        let readLedger = ReaderAutoSearchReadLedger(
            limits: ReaderAutoSearchLimits(maxReadDispatches: 3),
            deadline: rlNow.addingTimeInterval(15),
            now: { rlNow },
            isAllowed: { true }
        )
        _ = await readLedger.readBatch(
            candidates: [rlHit(10), rlHit(11), rlHit(12)],
            read: { hit in rlDocument(hit) },
            onDispatch: { _, _ in }
        )
        let preReader = ReaderAutoSearchPreReader(
            prefetch: { _ in nil },
            limits: .standard,
            deadline: rlNow.addingTimeInterval(15),
            now: { rlNow },
            isAllowed: { true }
        )
        let context = ReaderAutoSearchRunContext(
            runID: UUID(),
            authorizationEpoch: 1,
            limits: .standard,
            phaseDeadline: rlNow.addingTimeInterval(9),
            absoluteDeadline: rlNow.addingTimeInterval(15),
            gate: ReaderAutoSearchRunGate(),
            searchLedger: searchLedger,
            readLedger: readLedger,
            preReader: preReader,
            readHandler: { hit in rlDocument(hit) },
            isAllowed: { true },
            invalidateClosure: {}
        )
        let combined = await context.supplementSearchAndRead(
            query: EvidenceQuery(text: "iPhone 17 销量 更多", recency: .month, role: .clause),
            provider: .tavily
        )
        XCTAssertEqual(combined.search, .denied(.readBudget))
        XCTAssertNil(combined.read)
        XCTAssertEqual(searchCalls.current, 1, "no search may start without a paired read ticket")
        XCTAssertEqual(ticket.used, 1)
    }

    func testSupplementUsesSummaryDeadlineAndOneExtraPageAfterInitialThreeReads() async {
        let clock = RLLocked(rlNow)
        let searchCalls = RLLocked(0)
        let readCalls = RLLocked(0)
        let ticket = SearchAttemptTicket(limit: 6)
        let searchLedger = ReaderAutoSearchSearchLedger(
            plan: EvidenceQueryPlan(
                queries: [
                    EvidenceQuery(text: "iPhone 17 销量", recency: .month, role: .original),
                    EvidenceQuery(text: "iPhone 17 销量 最新 进展 分析", recency: .month, role: .followup),
                ],
                recency: .month
            ),
            intent: rlIntent(),
            language: .zh,
            settings: ReaderAutoSearchSearchSettings(enabledProviders: [.tavily]),
            localURLs: [],
            search: { _, _, ticket in
                let call = searchCalls.with { value -> Int in
                    value += 1
                    return value
                }
                _ = ticket.consume()
                let hits = call == 1
                    ? [rlHit(1, domain: "one.example"), rlHit(2, domain: "two.example")]
                    : [rlHit(5, domain: "five.example")]
                return SearchBatch(
                    hits: hits,
                    providers: [.tavily],
                    attempts: 1,
                    failovers: 0,
                    fetchedAt: rlNow
                )
            },
            ticket: ticket,
            limits: .standard,
            deadline: rlNow.addingTimeInterval(9),
            now: { clock.current },
            isAllowed: { true }
        )
        _ = await searchLedger.runInitial(onUpdate: { _ in })
        let pending = await searchLedger.pendingQuerySlots()
        XCTAssertEqual(pending.map(\.id), ["Q2"])
        guard let entry = (await searchLedger.candidateEntries()).first else {
            return XCTFail("initial search must admit candidates")
        }
        let readLedger = ReaderAutoSearchReadLedger(
            limits: .standard,
            deadline: rlNow.addingTimeInterval(9),
            now: { clock.current },
            isAllowed: { true }
        )
        let initialReads = await readLedger.readBatch(
            candidates: [rlHit(10), rlHit(11), rlHit(12)],
            read: { hit in
                readCalls.with { $0 += 1 }
                return rlDocument(hit)
            },
            onDispatch: { _, _ in }
        )
        XCTAssertEqual(initialReads.successes, 3)

        let preReader = ReaderAutoSearchPreReader(
            prefetch: { _ in nil },
            limits: .standard,
            deadline: rlNow.addingTimeInterval(9),
            now: { clock.current },
            isAllowed: { true }
        )
        let context = ReaderAutoSearchRunContext(
            runID: UUID(),
            authorizationEpoch: 1,
            limits: .standard,
            phaseDeadline: rlNow.addingTimeInterval(9),
            absoluteDeadline: rlNow.addingTimeInterval(15),
            gate: ReaderAutoSearchRunGate(),
            searchLedger: searchLedger,
            readLedger: readLedger,
            preReader: preReader,
            readHandler: { hit in
                readCalls.with { $0 += 1 }
                return rlDocument(hit)
            },
            isAllowed: { true },
            invalidateClosure: {}
        )

        clock.with { $0 = rlNow.addingTimeInterval(12) }
        let beforeWindow = await context.supplementRead(handle: entry.handle)
        XCTAssertEqual(beforeWindow, .denied(.deadline))

        let summaryDeadline = rlNow.addingTimeInterval(24)
        await context.extendSupplementDeadlines(to: summaryDeadline)
        let combined = await context.supplementSearchAndRead(
            query: pending[0].query,
            provider: .tavily
        )
        guard case .completed(batch: _, added: let added) = combined.search,
              let readResult = combined.read,
              case .completed(let read) = readResult else {
            return XCTFail("summary window and the one extra page must allow the follow-up search/read")
        }
        XCTAssertEqual(added.count, 1)
        XCTAssertEqual(read.successes, 4)
        XCTAssertEqual(searchCalls.current, 2)
        XCTAssertEqual(readCalls.current, 4)
        let after = await context.snapshot()
        XCTAssertTrue(after.pendingQueries.isEmpty)
        XCTAssertEqual(after.read.remainingSupplementSuccesses, 0)

        let exhausted = await context.supplementRead(handle: entry.handle)
        XCTAssertEqual(exhausted, .denied(.readBudget))
    }

    func testContextSnapshotStageHandleAndImmediateInvalidationRejectLateOperations() async {
        let searchLedger = ReaderAutoSearchSearchLedger(
            plan: EvidenceQueryPlan(
                queries: [EvidenceQuery(text: "iPhone 17 销量", recency: .month, role: .original)],
                recency: .month
            ),
            intent: rlIntent(),
            language: .zh,
            settings: ReaderAutoSearchSearchSettings(enabledProviders: [.tavily]),
            localURLs: [],
            search: { _, _, ticket in
                _ = ticket.consume()
                return SearchBatch(
                    hits: [rlHit(1, domain: "one.example")],
                    providers: [.tavily],
                    attempts: 1,
                    failovers: 0,
                    fetchedAt: rlNow
                )
            },
            ticket: SearchAttemptTicket(limit: 6),
            limits: .standard,
            deadline: rlNow.addingTimeInterval(15),
            now: { rlNow },
            isAllowed: { true }
        )
        _ = await searchLedger.runInitial(onUpdate: { _ in })
        let entries = await searchLedger.candidateEntries()
        guard let handle = entries.first?.handle else {
            return XCTFail("admitted candidate must have a handle")
        }
        let readLedger = ReaderAutoSearchReadLedger(
            limits: .standard,
            deadline: rlNow.addingTimeInterval(15),
            now: { rlNow },
            isAllowed: { true }
        )
        let reads = RLLocked(0)
        let preReader = ReaderAutoSearchPreReader(
            prefetch: { _ in nil },
            limits: .standard,
            deadline: rlNow.addingTimeInterval(15),
            now: { rlNow },
            isAllowed: { true }
        )
        let invalidations = RLLocked(0)
        let context = ReaderAutoSearchRunContext(
            runID: UUID(),
            authorizationEpoch: 7,
            limits: .standard,
            phaseDeadline: rlNow.addingTimeInterval(9),
            absoluteDeadline: rlNow.addingTimeInterval(15),
            gate: ReaderAutoSearchRunGate(),
            searchLedger: searchLedger,
            readLedger: readLedger,
            preReader: preReader,
            readHandler: { hit in
                reads.with { $0 += 1 }
                return rlDocument(hit)
            },
            isAllowed: { true },
            invalidateClosure: { invalidations.with { $0 += 1 } }
        )
        context.recordStage(.read)
        let snapshot = await context.snapshot()
        XCTAssertEqual(snapshot.authorizationEpoch, 7)
        XCTAssertEqual(snapshot.stage, .read)
        XCTAssertFalse(snapshot.invalidated)
        XCTAssertEqual(snapshot.candidates.first?.handle, handle)

        let read = await context.supplementRead(handle: handle)
        guard case .completed(let completed) = read else {
            return XCTFail("unread admitted candidate should be readable within budget")
        }
        XCTAssertEqual(completed.successes, 1)
        XCTAssertEqual(reads.current, 1)

        context.invalidate()
        let invalidated = await context.snapshot()
        XCTAssertTrue(invalidated.invalidated)
        XCTAssertGreaterThanOrEqual(invalidations.current, 1)

        let late = await context.supplementRead(handle: handle)
        guard case .denied = late else {
            return XCTFail("invalidated context must not dispatch or accept late reads")
        }
        XCTAssertEqual(reads.current, 1)
    }
}
