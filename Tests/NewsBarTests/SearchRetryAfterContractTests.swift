import XCTest
@testable import NewsBar

/// An injected HTTP transport, not a live provider. The first response may
/// suspend while a later request receives a longer cooldown.
private actor RetryAfterTransportFixture {
    let firstStarted: XCTestExpectation?
    private let initialHeader: String
    private let delayedHeader: String?
    private var releaseFirst = false
    private var firstWaiter: CheckedContinuation<Void, Never>?
    private(set) var calls = 0

    init(initialHeader: String, delayedHeader: String? = nil, firstStarted: XCTestExpectation? = nil) {
        self.initialHeader = initialHeader
        self.delayedHeader = delayedHeader
        self.firstStarted = firstStarted
    }

    func releaseDelayedResponse() {
        releaseFirst = true
        firstWaiter?.resume()
        firstWaiter = nil
    }

    func send(_ request: URLRequest) async throws -> (Data, URLResponse) {
        calls += 1
        let sequence = calls
        var header: String?
        if sequence == 1, firstStarted != nil {
            firstStarted?.fulfill()
            if !releaseFirst {
                await withCheckedContinuation { firstWaiter = $0 }
            }
            header = delayedHeader
        } else if sequence == 1 || (sequence == 2 && firstStarted != nil) {
            header = initialHeader
        }
        let url = try XCTUnwrap(request.url)
        if let header {
            return (Data(), try XCTUnwrap(HTTPURLResponse(
                url: url, statusCode: 429, httpVersion: nil,
                headerFields: ["Retry-After": header]
            )))
        }
        return (Data(#"{"results":[{"url":"https://example.invalid/article","title":"Synthetic result"}]}"#.utf8),
                try XCTUnwrap(HTTPURLResponse(url: url, statusCode: 200, httpVersion: nil, headerFields: nil)))
    }
}

final class SearchRetryAfterContractTests: XCTestCase {
    private let configuration = SearchRouterConfiguration(enabled: [.tavily], keys: [:])

    private func query(_ text: String) -> SearchQuery {
        SearchQuery(text: text, recency: .week, maxResults: 5)
    }

    private func search(
        _ text: String, router: SearchRouter, ticket: SearchAttemptTicket
    ) async throws -> SearchBatch {
        try await router.search(query(text), configuration: configuration, useCache: false, ticket: ticket)
    }

    private func failure(
        _ text: String, router: SearchRouter, ticket: SearchAttemptTicket
    ) async throws -> SearchUnavailableError {
        do {
            _ = try await search(text, router: router, ticket: ticket)
            XCTFail("Expected search to be unavailable")
            return SearchUnavailableError(failures: [])
        } catch let error as SearchUnavailableError {
            return error
        }
    }

    private func makeRouter(
        fixture: RetryAfterTransportFixture, clock: ResearchTestClock,
        quota: SearchQuotaStore, ledger: ResearchLedger? = nil
    ) throws -> SearchRouter {
        let provider = TavilySearchProvider(
            endpoint: URL(string: "https://example.invalid/search")!,
            transport: { request in try await fixture.send(request) }
        )
        return SearchRouter(
            providers: [provider], cache: ResearchCacheStore(directoryURL: try researchTestDirectory()),
            now: { clock.now }, ledger: ledger, quota: quota
        )
    }

    func testLongNumericRetryAfterIsNotTruncatedAndSkipsDispatchAndQuota() async throws {
        let clock = ResearchTestClock(Date(timeIntervalSince1970: 1_800_000_000))
        let fixture = RetryAfterTransportFixture(initialHeader: "90001")
        let quota = SearchQuotaStore(fileURL: nil, now: { clock.now })
        let ledger = ResearchLedger(fileURL: try researchTestDirectory().appendingPathComponent("ledger.json"))
        let router = try makeRouter(fixture: fixture, clock: clock, quota: quota, ledger: ledger)
        let first = SearchAttemptTicket(limit: 1)
        _ = try await failure("first", router: router, ticket: first)
        XCTAssertEqual(first.used, 1)
        let advertised = await router.cooldownRemaining(for: .tavily)
        XCTAssertEqual(advertised, 90001, accuracy: 0.1)

        // A distinct intent just beyond the old one-day cap still must be free.
        clock.advance(86401)
        let before = await quota.snapshot(for: .tavily, keyed: false)
        let blocked = SearchAttemptTicket(limit: 1)
        _ = try await failure("distinct intent before expiry", router: router, ticket: blocked)
        let after = await quota.snapshot(for: .tavily, keyed: false)
        let callsBeforeExpiry = await fixture.calls
        XCTAssertEqual(blocked.used, 0)
        XCTAssertEqual(after, before)
        XCTAssertEqual(callsBeforeExpiry, 1)

        clock.advance(3601)
        let permitted = SearchAttemptTicket(limit: 1)
        let batch = try await search("distinct intent after expiry", router: router, ticket: permitted)
        XCTAssertEqual(batch.hits.count, 1)
        XCTAssertEqual(permitted.used, 1)
        let finalCalls = await fixture.calls
        XCTAssertEqual(finalCalls, 2)
    }

    func testLateShortResponseCannotReplaceLongerInMemoryCooldown() async throws {
        let clock = ResearchTestClock(Date(timeIntervalSince1970: 1_800_000_000))
        let firstStarted = expectation(description: "first synthetic HTTP dispatch started")
        // Two requests were admitted before either 429; the earlier request
        // returns later with a shorter delay. The router must preserve max.
        let fixture = RetryAfterTransportFixture(initialHeader: "7200", delayedHeader: "5", firstStarted: firstStarted)
        let quota = SearchQuotaStore(fileURL: nil, now: { clock.now })
        let router = try makeRouter(fixture: fixture, clock: clock, quota: quota)
        let delayed = SearchAttemptTicket(limit: 1)
        let late = Task { try await self.failure("first in flight", router: router, ticket: delayed) }
        await fulfillment(of: [firstStarted], timeout: 5)
        let immediate = SearchAttemptTicket(limit: 1)
        do {
            _ = try await failure("second in flight", router: router, ticket: immediate)
        } catch {
            await fixture.releaseDelayedResponse()
            _ = try? await late.value
            throw error
        }
        await fixture.releaseDelayedResponse()
        _ = try await late.value
        XCTAssertEqual(delayed.used, 1)
        XCTAssertEqual(immediate.used, 1)
        let remaining = await router.cooldownRemaining(for: .tavily)
        XCTAssertEqual(remaining, 7200, accuracy: 0.1)

        clock.advance(61)
        let before = await quota.snapshot(for: .tavily, keyed: false)
        let skip = SearchAttemptTicket(limit: 1)
        _ = try await failure("third before longer expiry", router: router, ticket: skip)
        let count = await fixture.calls
        let after = await quota.snapshot(for: .tavily, keyed: false)
        XCTAssertEqual(skip.used, 0)
        XCTAssertEqual(count, 2)
        XCTAssertEqual(before, after)
    }
    func testHTTPDateRetryAfterAndDurableCooldownSurviveFreshRouter() async throws {
        let start = Date()
        let clock = ResearchTestClock(start)
        let formatter = DateFormatter()
        formatter.locale = Locale(identifier: "en_US_POSIX")
        formatter.timeZone = TimeZone(secondsFromGMT: 0)
        formatter.dateFormat = "EEE, dd MMM yyyy HH:mm:ss 'GMT'"
        let header = formatter.string(from: start.addingTimeInterval(90001))
        let fixture = RetryAfterTransportFixture(initialHeader: header)
        let quota = SearchQuotaStore(fileURL: nil, now: { clock.now })
        let file = try researchTestDirectory().appendingPathComponent("ledger.json")
        let router = try makeRouter(fixture: fixture, clock: clock, quota: quota, ledger: ResearchLedger(fileURL: file))
        _ = try await failure("date delay", router: router, ticket: SearchAttemptTicket(limit: 1))
        let remaining = await router.cooldownRemaining(for: .tavily)
        // The HTTP parser uses the wall clock; allow normal execution latency.
        XCTAssertEqual(remaining, 90001, accuracy: 5)
        clock.advance(86401)
        let fresh = try makeRouter(fixture: fixture, clock: clock, quota: quota, ledger: ResearchLedger(fileURL: file))
        let before = await quota.snapshot(for: .tavily, keyed: false)
        let ticket = SearchAttemptTicket(limit: 1)
        _ = try await failure("different intent after relaunch", router: fresh, ticket: ticket)
        let after = await quota.snapshot(for: .tavily, keyed: false)
        let count = await fixture.calls
        XCTAssertEqual(ticket.used, 0)
        XCTAssertEqual(before, after)
        XCTAssertEqual(count, 1)
    }

    func testLateSuccessDoesNotClearAnotherRequestsCooldown() async throws {
        let clock = ResearchTestClock(Date(timeIntervalSince1970: 1_800_000_000))
        let firstStarted = expectation(description: "first synthetic HTTP dispatch started")
        let fixture = RetryAfterTransportFixture(initialHeader: "7200", firstStarted: firstStarted)
        let quota = SearchQuotaStore(fileURL: nil, now: { clock.now })
        let router = try makeRouter(fixture: fixture, clock: clock, quota: quota)
        let late = Task { try await self.search("first in flight", router: router, ticket: SearchAttemptTicket(limit: 1)) }
        await fulfillment(of: [firstStarted], timeout: 5)
        do {
            _ = try await failure("second in flight", router: router, ticket: SearchAttemptTicket(limit: 1))
        } catch {
            await fixture.releaseDelayedResponse()
            _ = try? await late.value
            throw error
        }
        await fixture.releaseDelayedResponse()
        let completed = try await late.value
        XCTAssertEqual(completed.hits.count, 1)
        let remaining = await router.cooldownRemaining(for: .tavily)
        XCTAssertEqual(remaining, 7200, accuracy: 0.1)
        let before = await quota.snapshot(for: .tavily, keyed: false)
        let ticket = SearchAttemptTicket(limit: 1)
        _ = try await failure("third before expiry", router: router, ticket: ticket)
        let after = await quota.snapshot(for: .tavily, keyed: false)
        XCTAssertEqual(before, after)
        XCTAssertEqual(ticket.used, 0)
        let count = await fixture.calls
        XCTAssertEqual(count, 2)
    }
}
