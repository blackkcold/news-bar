import XCTest
@testable import NewsBar

/// The publisher map decides how many independent sources a report has, so
/// every pair in it is asserted here rather than left to review.
///
/// Two kinds of entry need protection:
///
/// - a **merge** that is wrong hides a real second source, and the reader is
///   told a claim is corroborated by one newsroom twice;
/// - a **missing merge** keeps the double count this feature was written to fix.
///
/// The negative cases matter as much as the positive ones. China News Service
/// and Nielsen are each named in the catalog's own comment as things that must
/// stay separate, because both look like they belong and neither does.
final class PublisherCatalogTests: XCTestCase {
    func testKnownPublisherPairsCollapse() {
        let pairs: [(String, String, String)] = [
            // domainA, domainB, shared key
            ("bbc.com", "bbc.co.uk", "bbc"),
            ("news.cn", "xinhuanet.com", "xinhua"),
            ("techinsights.com", "strategyanalytics.com", "techinsights"),
            ("gfk.com", "nielseniq.com", "nielseniq"),
            ("sina.com.cn", "sina.cn", "sina"),
        ]

        for (left, right, expected) in pairs {
            XCTAssertEqual(PublisherCatalog.publisher(for: left), expected, left)
            XCTAssertEqual(PublisherCatalog.publisher(for: right), expected, right)
            XCTAssertEqual(
                PublisherCatalog.publisher(for: left),
                PublisherCatalog.publisher(for: right),
                "\(left) and \(right) are one publisher"
            )
        }
    }

    /// China News Service is a *different* national wire from Xinhua, and this
    /// machine's reports cite both side by side. Merging them would silently
    /// delete an independent source.
    func testChinaNewsServiceStaysSeparateFromXinhua() {
        XCTAssertEqual(
            PublisherCatalog.publisher(for: "chinanews.com.cn"),
            "chinanews.com.cn"
        )
        XCTAssertNotEqual(
            PublisherCatalog.publisher(for: "chinanews.com.cn"),
            PublisherCatalog.publisher(for: "xinhuanet.com")
        )
    }

    /// Nielsen sold its retail measurement business (which became NIQ) in 2021.
    /// The two are separate companies, so citing one does not corroborate the
    /// other.
    func testNielsenStaysSeparateFromNielsenIQ() {
        XCTAssertEqual(PublisherCatalog.publisher(for: "nielsen.com"), "nielsen.com")
        XCTAssertNotEqual(
            PublisherCatalog.publisher(for: "nielsen.com"),
            PublisherCatalog.publisher(for: "nielseniq.com")
        )
    }

    /// A host that serves other organisations' documents is not their author.
    /// `dfcfw.com` hosts listed-company filings and other brokers' research
    /// reports, so folding it into eastmoney would credit Eastmoney with work
    /// it did not write.
    func testDocumentHostIsNotTreatedAsTheAuthor() {
        XCTAssertEqual(PublisherCatalog.publisher(for: "dfcfw.com"), "dfcfw.com")
        XCTAssertNotEqual(
            PublisherCatalog.publisher(for: "dfcfw.com"),
            PublisherCatalog.publisher(for: "eastmoney.com")
        )
    }

    /// The map is a no-op for the overwhelming majority: an unknown domain is
    /// its own publisher, or the catalog would collapse unrelated outlets.
    func testUnknownDomainsKeyToThemselves() {
        for domain in ["example.org", "reuters.com", "thepaper.cn", "some-new-site.example"] {
            XCTAssertEqual(PublisherCatalog.publisher(for: domain), domain, domain)
        }
    }

    /// The map is keyed by registrable domain, so a stored full host still
    /// resolves. Old records persisted `domain` before it was normalized;
    /// an exact-match lookup would miss `m.sohu.com` and `pdf.dfcfw.com`.
    func testSubdomainsResolveToThePublisherKey() {
        XCTAssertEqual(PublisherCatalog.publisher(for: "www.bbc.com"), "bbc")
        XCTAssertEqual(PublisherCatalog.publisher(for: "app.xinhuanet.com"), "xinhua")
        XCTAssertEqual(PublisherCatalog.publisher(for: "m.news.cn"), "xinhua")
        XCTAssertEqual(PublisherCatalog.publisher(for: "pdf.dfcfw.com"), "dfcfw.com")
    }

    /// Every entry must actually change something. A value equal to its own key
    /// is a no-op left behind by an edit, and it misleads the next reader into
    /// thinking a pair was reviewed when it was not.
    func testNoEntryIsAnIdentityMapping() {
        let domains = [
            "bbc.com", "bbc.co.uk", "news.cn", "xinhuanet.com",
            "techinsights.com", "strategyanalytics.com",
            "gfk.com", "nielseniq.com", "sina.com.cn", "sina.cn",
        ]
        for domain in domains {
            XCTAssertNotEqual(
                PublisherCatalog.publisher(for: domain), domain,
                "\(domain) maps to itself, which means the entry is dead weight"
            )
        }
    }
}
