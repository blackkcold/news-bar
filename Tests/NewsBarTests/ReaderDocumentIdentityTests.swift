import XCTest
@testable import NewsBar

final class ReaderDocumentIdentityTests: XCTestCase {
    func testFragmentOnlyNavigationStaysInTheSameDocument() {
        XCTAssertTrue(ReaderDocumentIdentity.isSameDocument(
            "https://news.example/story",
            "https://news.example/story#section-2"
        ))
        XCTAssertTrue(ReaderDocumentIdentity.isSameDocument(
            "https://news.example/story#top",
            "https://news.example/story#comments"
        ))
    }

    func testTrackingParameterRewriteIsStillTheSameDocument() {
        XCTAssertTrue(ReaderDocumentIdentity.isSameDocument(
            "https://news.example/story?utm_source=feed",
            "https://news.example/story"
        ))
    }

    func testPathOrQueryChangeIsANewDocument() {
        XCTAssertFalse(ReaderDocumentIdentity.isSameDocument(
            "https://news.example/story",
            "https://news.example/another-story"
        ))
        XCTAssertFalse(ReaderDocumentIdentity.isSameDocument(
            "https://news.example/story?page=1",
            "https://news.example/story?page=2"
        ))
        XCTAssertFalse(ReaderDocumentIdentity.isSameDocument("", "https://news.example/story"))
    }
}
