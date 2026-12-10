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
}
