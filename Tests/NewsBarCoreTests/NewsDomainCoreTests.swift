import Foundation
import NewsBarCore
import XCTest

final class NewsDomainCoreTests: XCTestCase {
    func testSourceWireShapeAndIdentity() throws {
        let fixtures: [(String, NewsSource, String, Bool)] = [
            (#"{"type":"weibo"}"#, .weibo, "weibo", true),
            (#"{"type":"bilibili"}"#, .bilibili, "bilibili", true),
            (#"{"type":"rss","name":"Tech","url":"https://example.com/feed"}"#,
             .rss(name: "Tech", url: "https://example.com/feed"), "https://example.com/feed", false),
        ]
        let decoder = JSONDecoder()
        let encoder = JSONEncoder()
        for (json, source, id, builtIn) in fixtures {
            let data = Data(json.utf8)
            let decoded = try decoder.decode(NewsSource.self, from: data)
            XCTAssertEqual(decoded, source)
            XCTAssertEqual(decoded.id, id)
            XCTAssertEqual(decoded.isBuiltIn, builtIn)
            let actual = try XCTUnwrap(JSONSerialization.jsonObject(with: encoder.encode(decoded)) as? [String: String])
            let expected = try XCTUnwrap(JSONSerialization.jsonObject(with: data) as? [String: String])
            XCTAssertEqual(actual, expected)
        }
        XCTAssertThrowsError(try decoder.decode(NewsSource.self, from: Data(#"{"type":"future"}"#.utf8)))
        XCTAssertThrowsError(try decoder.decode(NewsSource.self, from: Data(#"{"type":"rss","name":"Tech"}"#.utf8)))
    }

    func testCanonicalURLPreservesBusinessQueryAndEncoding() {
        let raw = " HTTPS://EXAMPLE.COM/a?b=2&a=1&utm_medium=r&x=two%20words#section "
        XCTAssertEqual(NewsContentIdentity.canonicalURL(raw),
                       "https://example.com/a?b=2&a=1&x=two%20words")
        XCTAssertEqual(NewsContentIdentity.canonicalURL("https://example.com/a?%75tm_source=x&fbclid=y"),
                       "https://example.com/a")
        XCTAssertNotEqual(NewsContentIdentity.canonicalURL("https://example.com/a?b=2&a=1"),
                          NewsContentIdentity.canonicalURL("https://example.com/a?a=1&b=2"))
    }

    func testReadingEventWireNamesAndWeightsStayStable() throws {
        let cases: [(InterestEventKind, String, Double)] = [
            (.impression, "impression", 0), (.opened, "opened", 0.15),
            (.browsed, "browsed", 0.25), (.qualifiedRead, "qualifiedRead", 1),
            (.deepRead, "deepRead", 1.5), (.externalHandoff, "externalHandoff", 0),
            (.failed, "failed", 0), (.blocked, "blocked", 0),
        ]
        for (event, name, strength) in cases {
            let encoded = try JSONEncoder().encode(event)
            XCTAssertEqual(try JSONDecoder().decode(String.self, from: encoded), name)
            XCTAssertEqual(try JSONDecoder().decode(InterestEventKind.self, from: encoded), event)
            XCTAssertEqual(event.strength, strength)
        }
    }
}
