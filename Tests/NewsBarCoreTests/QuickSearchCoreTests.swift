import XCTest
import NewsBarCore

/// Pure checks for the Core matcher. No app, WebKit, storage or network is
/// involved; these run in a process that never opens a window.
final class QuickSearchCoreTests: XCTestCase {
    func testNormalizationFoldsWidthCaseAndPunctuation() {
        XCTAssertEqual(QuickSearchText.normalized("  Hello,   World!  "), "hello world")
        XCTAssertEqual(QuickSearchText.normalized("Ａ１６"), "a16")
        XCTAssertEqual(QuickSearchText.normalized(" Ｆｏｌｄ　6 "), "fold 6")
    }

    func testCJKBigramsFindCompoundInsideLongerSentence() {
        let query = QuickSearchText.makeQuery("华为手机")
        let text = QuickSearchText.normalized("华为发布新手机")
        XCTAssertFalse(query.terms.isEmpty)
        XCTAssertTrue(query.terms.allSatisfy {
            QuickSearchText.termIsSatisfied($0, in: text)
        })
    }

    func testModelSignatureRejectsNeighbouringSeries() {
        let query = QuickSearchText.makeQuery("iPhone 16")
        XCTAssertNil(QuickSearchScoring.score(query: query, title: "iPhone 15 评测"))
        XCTAssertFalse(QuickSearchScoring.signaturesMatch(query, in: "iPhone 15 评测"))
    }

    func testModelSignatureMatchesJoinedProductName() throws {
        let query = QuickSearchText.makeQuery("iPhone 16")
        let score = try XCTUnwrap(
            QuickSearchScoring.score(query: query, title: "iPhone 16 Pro 发布")
        )
        XCTAssertEqual(score.quality, .titlePhrase)
        XCTAssertEqual(score.score, 955)
    }

    func testCompactProductNameMatchesSpacedTitle() throws {
        let query = QuickSearchText.makeQuery("Fold 6")
        let score = try XCTUnwrap(
            QuickSearchScoring.score(query: query, title: "Fold6 上手")
        )
        XCTAssertEqual(score.quality, .titlePhrase)
    }

    func testExactTitleOutranksBodyPhrase() throws {
        let query = QuickSearchText.makeQuery("alpha")
        let exact = try XCTUnwrap(
            QuickSearchScoring.score(query: query, title: "Alpha")
        )
        let body = try XCTUnwrap(
            QuickSearchScoring.score(query: query, title: "Beta", body: "alpha")
        )
        XCTAssertEqual(exact.quality, .titleExact)
        XCTAssertEqual(exact.score, 1_115)
        XCTAssertEqual(body.quality, .bodyPhrase)
        XCTAssertGreaterThan(exact.score, body.score)
    }

    // MARK: - Mixed scripts and stop words

    func testLatinWordDoesNotMatchInsideAnotherWord() {
        let query = QuickSearchText.makeQuery("work")
        // "work" used to match "network" through the compact substring path.
        XCTAssertNil(QuickSearchScoring.score(query: query, title: "Network security"))
        // A one-word query that appears as a whole word in the title is the
        // phrase tier by definition: there is no longer phrase to look for.
        XCTAssertEqual(
            QuickSearchScoring.score(query: query, title: "Remote work policy")?.quality,
            .titlePhrase
        )
    }

    func testShortLatinTermIsNotATitlePhraseInsideAWord() {
        let query = QuickSearchText.makeQuery("ai")
        XCTAssertNil(QuickSearchScoring.score(query: query, title: "Said the model"))
        XCTAssertEqual(
            QuickSearchScoring.score(query: query, title: "AI 助手")?.quality,
            .titlePhrase
        )
    }

    func testStopWordIsNotAnAnchorButThePhraseIsKept() throws {
        let query = QuickSearchText.makeQuery("Apple at Work")
        // "at" stays in the phrase text ...
        XCTAssertEqual(query.normalized, "apple at work")
        XCTAssertEqual(query.terms.count, 3)
        // ... but is not a requirement of its own.
        XCTAssertEqual(query.requirementCount, 2)

        let exact = try XCTUnwrap(
            QuickSearchScoring.score(query: query, title: "Apple at Work")
        )
        XCTAssertEqual(exact.quality, .titleExact)

        // Sharing only the preposition is not a partial match.
        XCTAssertNil(QuickSearchScoring.score(query: query, title: "Dinner at home"))
        XCTAssertNil(QuickSearchScoring.score(query: query, title: "Network security"))
    }

    func testLeadingBilingualNameIsOneRequirement() throws {
        let query = QuickSearchText.makeQuery("苹果 Apple at Work 活动")
        XCTAssertEqual(query.normalized, "苹果 apple at work 活动")
        XCTAssertEqual(query.requirementCount, 3)

        // The English programme name satisfies the bilingual name requirement,
        // so a canonical "Apple at Work" page is a whole match, not a partial.
        let programme = try XCTUnwrap(
            QuickSearchScoring.score(query: query, title: "Apple at Work 活动方案")
        )
        XCTAssertEqual(programme.quality, .allTerms)

        // A page that only carries one script and no topic is not a match.
        XCTAssertNil(
            QuickSearchScoring.score(query: query, title: "苹果手机壳新品上架")
        )
    }

    func testBilingualGroupingNeedsANameAndATopic() {
        // Two requirements only: the pair must not collapse into one.
        let query = QuickSearchText.makeQuery("iPhone 销量")
        XCTAssertEqual(query.requirementCount, 2)
        XCTAssertEqual(
            QuickSearchScoring.score(query: query, title: "手机销量榜")?.quality,
            .partial
        )
    }
}
