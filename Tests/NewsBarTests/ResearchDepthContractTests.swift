import XCTest
@testable import NewsBar

/// The contract answers one question: did this report add anything the pushed
/// article did not already contain, from more than one publisher? It is
/// measured, not enforced, so these tests pin the counting rules rather than a
/// user-facing gate.
final class ResearchDepthContractTests: XCTestCase {

    // MARK: - What counts

    func testSeedQuotesDoNotCountAsExtension() {
        let seed = "https://seed.example.com/story"
        let contract = evaluate(
            [
                fixture(url: seed, quote: "销量达到 120 万台", angle: .time),
                fixture(url: "https://alpha.com/a", quote: "市场份额达到 32%", angle: .structure),
            ],
            seedURL: seed
        )

        XCTAssertEqual(contract.nonSeedQuotes, 1)
        XCTAssertEqual(contract.nonSeedDomains, 1)
    }

    func testUnverifiedQuoteDoesNotCount() {
        let document = ResearchDocument(
            url: "https://alpha.com/a",
            title: "title",
            text: "页面里没有这句话",
            source: .direct
        )
        let candidate = EvidenceCandidate(
            url: "https://alpha.com/a",
            title: "title",
            quote: "销量达到 120 万台",
            claim: "",
            stance: .supports,
            angle: .time,
            fetchedAt: Date(timeIntervalSince1970: 0)
        )

        let contract = ResearchDepthContract.evaluate(
            candidates: [candidate],
            documents: [document.canonicalURL: document],
            seedURL: nil,
            depth: .deep,
            topicKind: .business
        )

        XCTAssertEqual(contract.nonSeedQuotes, 0)
    }

    /// Chinese numerals are not figures for this purpose: "前三名" is a claim
    /// about a ranking, not a number a reader can check. The pipeline's figure
    /// checks use the same ASCII-only rule.
    func testOnlyAsciiFiguresCountAsFactBearing() {
        let contract = evaluate(
            [
                fixture(url: "https://alpha.com/a", quote: "前三名分别是甲、乙、丙", angle: .structure),
                fixture(url: "https://beta.com/b", quote: "销量达到 120 万台", angle: .time),
            ]
        )

        XCTAssertEqual(contract.factBearingQuotes, 1)
    }

    func testDomainsAreDistinct() {
        let contract = evaluate(
            [
                fixture(url: "https://alpha.com/a1", quote: "销量达到 120 万台", angle: .time),
                fixture(url: "https://alpha.com/a2", quote: "市场份额达到 32%", angle: .structure),
            ]
        )

        XCTAssertEqual(contract.nonSeedQuotes, 2)
        XCTAssertEqual(contract.nonSeedDomains, 1)
    }

    // MARK: - Thresholds

    func testPoliticalTopicNeedsFewerMandatoryAngles() {
        XCTAssertEqual(
            ResearchDepthContract.mandatoryAngles(for: .political),
            [.time],
            "a state visit has no competitor set and no market share"
        )
        XCTAssertEqual(
            ResearchDepthContract.mandatoryAngles(for: .business),
            [.time, .compare, .structure]
        )
    }

    /// Six verified quotes, three angles with two facts each, three publishers:
    /// this is what a deep run that crossed the bar looks like.
    func testDeepReportCrossesTheContract() {
        let contract = evaluate(
            [
                fixture(url: "https://alpha.com/a1", quote: "2026 年销量 120 万台", angle: .time),
                fixture(url: "https://beta.com/b1", quote: "2025 年同期 150 万台", angle: .time),
                fixture(url: "https://gamma.com/c1", quote: "第一名份额 32%", angle: .structure),
                fixture(url: "https://alpha.com/a2", quote: "第二名份额 21%", angle: .structure),
                fixture(url: "https://beta.com/b2", quote: "美国市场同比增长 4%", angle: .compare),
                fixture(url: "https://gamma.com/c2", quote: "欧洲市场同比下降 2%", angle: .compare),
            ]
        )

        XCTAssertEqual(contract.nonSeedQuotes, 6)
        XCTAssertEqual(contract.factBearingQuotes, 6)
        XCTAssertEqual(contract.nonSeedDomains, 3)
        XCTAssertEqual(contract.coveredAngles, 3)
        XCTAssertEqual(contract.mandatoryAnglesCovered, 3)
        XCTAssertTrue(contract.isMet, "unmet: \(contract.unmet)")
    }

    func testContractNamesWhatIsMissing() {
        let contract = evaluate(
            [fixture(url: "https://alpha.com/a", quote: "销量达到 120 万台", angle: .time)]
        )

        XCTAssertFalse(contract.isMet)
        XCTAssertEqual(
            contract.unmet,
            [
                "nonSeedQuotes",
                "factBearingQuotes",
                "nonSeedDomains",
                "coveredAngles",
                "mandatoryAngles",
            ]
        )
    }

    /// Facts from the pushed page already answer the reader's questions; they
    /// must not count as covered axes. Otherwise a run can pass the angle
    /// requirement without a single non-seed page addressing it.
    func testContractAnglesExcludeSeedFacts() {
        let seed = "https://seed.example.com/story"
        let contract = evaluate(
            [
                fixture(url: seed, quote: "2026 年销量 120 万台", angle: .time),
                fixture(url: seed, quote: "2025 年销量 150 万台", angle: .time),
                fixture(url: "https://alpha.com/a1", quote: "第一名份额 32%", angle: .structure),
                fixture(url: "https://beta.com/b1", quote: "第二名份额 21%", angle: .structure),
                fixture(url: "https://gamma.com/c1", quote: "美国市场增长 4%", angle: .cause),
                fixture(url: "https://alpha.com/c2", quote: "欧洲市场下降 2%", angle: .cause),
            ],
            seedURL: seed
        )

        XCTAssertEqual(contract.coveredAngles, 2, "time is seed-only and must not count")
        XCTAssertEqual(contract.mandatoryAnglesCovered, 1, "only structure is non-seed")
        XCTAssertTrue(contract.unmet.contains("coveredAngles"))
        XCTAssertTrue(contract.unmet.contains("mandatoryAngles"))
    }

    // MARK: - Fixtures

    private func fixture(
        url: String,
        quote: String,
        angle: ResearchAngle?
    ) -> (EvidenceCandidate, ResearchDocument) {
        let document = ResearchDocument(
            url: url,
            title: "title",
            text: "导语。\(quote)。结尾。",
            source: .direct
        )
        let candidate = EvidenceCandidate(
            url: url,
            title: "title",
            quote: quote,
            claim: "",
            stance: .supports,
            angle: angle,
            fetchedAt: Date(timeIntervalSince1970: 0)
        )
        return (candidate, document)
    }

    private func evaluate(
        _ fixtures: [(EvidenceCandidate, ResearchDocument)],
        seedURL: String? = nil,
        depth: ResearchDepth = .deep,
        topic: String = "2026 双十一手机销量"
    ) -> ResearchDepthContract {
        var documents: [String: ResearchDocument] = [:]
        for (_, document) in fixtures {
            documents[document.canonicalURL] = document
        }
        return ResearchDepthContract.evaluate(
            candidates: fixtures.map(\.0),
            documents: documents,
            seedURL: seedURL,
            depth: depth,
            topicKind: ResearchTopicKind.classify(topic)
        )
    }
}
