import XCTest
@testable import NewsBar

final class SourceTierCatalogTests: XCTestCase {
    func testRegistrableDomainUsesMultiPartSuffixes() {
        XCTAssertEqual(
            SourceTierCatalog.registrableDomain("www.people.com.cn"),
            "people.com.cn"
        )
        XCTAssertEqual(SourceTierCatalog.registrableDomain("bbc.co.uk"), "bbc.co.uk")
        XCTAssertEqual(
            SourceTierCatalog.registrableDomain("news.example.com"),
            "example.com"
        )
        XCTAssertEqual(
            SourceTierCatalog.registrableDomain("mp.weixin.qq.com"),
            "qq.com"
        )
        XCTAssertEqual(SourceTierCatalog.registrableDomain("127.0.0.1"), "127.0.0.1")
        XCTAssertEqual(SourceTierCatalog.registrableDomain("localhost"), "localhost")
    }

    func testKnownTiers() {
        let government = SourceTierCatalog.info(for: "https://www.court.gov.cn/notice")
        XCTAssertEqual(government.tier, .primary)
        XCTAssertTrue(government.isKnown)
        XCTAssertEqual(government.domain, "court.gov.cn")

        let wire = SourceTierCatalog.info(for: "https://www.reuters.com/world")
        XCTAssertEqual(wire.tier, .primary)
        XCTAssertTrue(wire.isKnown)

        let major = SourceTierCatalog.info(for: "https://www.thepaper.cn/newsDetail_forward_1")
        XCTAssertEqual(major.tier, .major)
        XCTAssertTrue(major.isKnown)

        let unknown = SourceTierCatalog.info(for: "https://blog.example.org/post")
        XCTAssertEqual(unknown.tier, .industry)
        XCTAssertFalse(unknown.isKnown)
        XCTAssertEqual(unknown.domain, "example.org")

        let social = SourceTierCatalog.info(for: "https://s.weibo.com/weibo?q=test")
        XCTAssertEqual(social.tier, .social)
        XCTAssertTrue(social.isKnown)
        XCTAssertEqual(social.domain, "weibo.com")

        let wechat = SourceTierCatalog.info(for: "https://mp.weixin.qq.com/s/abc")
        XCTAssertEqual(wechat.tier, .social)
        XCTAssertTrue(wechat.isKnown)
        XCTAssertEqual(wechat.domain, "qq.com")
    }

    /// A research house that runs the measurement is a first-party source for
    /// the number it publishes. It used to fall through to "unknown domain",
    /// which is tier 3 — so a report citing Counterpoint's own smartphone
    /// sales figure was graded exactly like a blog quoting Counterpoint, and a
    /// claim resting on that measurement alone could not become `supports`
    /// (`buildClaims` needs one tier-1/2 domain), which kept such a report at
    /// `unverified` even when every quoted line checked out verbatim.
    func testPrimaryResearchHousesAreTierOne() {
        for url in [
            "https://counterpointresearch.com/en/insights/china-double-11-smartphone-sales",
            "https://www.idc.com/getdoc.jsp?containerId=prCHC12345",
            "https://www.canalys.com/newsroom/china-smartphone-market",
            "https://www.trendforce.com/presscenter/news/20261126-12",
            "https://www.gfk.com/insights/smartphone-sales",
        ] {
            let info = SourceTierCatalog.info(for: url)
            XCTAssertEqual(info.tier, .primary, url)
            XCTAssertTrue(info.isKnown, url)
        }
    }

    /// Every entry in the research-house block, asserted one by one. A single
    /// spot check per block would let a typo in one domain silently leave it at
    /// the tier-3 default — the exact failure this change exists to fix, and one
    /// that produces no error anywhere, only a report that never verifies.
    func testEveryCataloguedResearchHouseDomainResolves() {
        let domains = [
            "counterpointresearch.com", "idc.com", "canalys.com", "gartner.com",
            "omdia.com", "techinsights.com", "strategyanalytics.com",
            "trendforce.com", "gfk.com", "nielsen.com", "nielseniq.com",
            "circana.com", "kantar.com", "ipsos.com", "euromonitor.com",
            "forrester.com", "sensortower.com",
            "caict.ac.cn", "cnnic.net.cn", "questmobile.com.cn", "analysys.cn",
            "iresearch.com.cn", "ccidconsulting.com", "cinno.com.cn",
            "sigmaintell.com",
            "caam.org.cn", "cpcaauto.com",
        ]
        for domain in domains {
            // Both the bare host and the www form, since the catalog normalizes
            // away the `www.` prefix and a future entry could be written either
            // way.
            for host in [domain, "www.\(domain)"] {
                let info = SourceTierCatalog.info(for: "https://\(host)/some/page")
                XCTAssertEqual(info.tier, .primary, host)
                XCTAssertTrue(info.isKnown, host)
                XCTAssertEqual(info.domain, domain, host)
            }
        }
    }

    /// The measurement bodies count, and one of them could not be caught by the
    /// suffix rules: `.ac.cn` is not in the academic list (which covers
    /// `.edu.cn`, `.edu` and `.ac.uk`), so CAICT — the institute that publishes
    /// China's telecom statistics — was graded as an unknown domain.
    ///
    /// The association is a different kind of entry and is asserted separately:
    /// it is tier 1 because its tally is the number of record, not because it
    /// measures anything. Calling it an "official measurement body" would be
    /// the exact misreading the catalog comment warns against.
    func testOfficialMeasurementBodiesAreTierOne() {
        let caict = SourceTierCatalog.info(for: "https://www.caict.ac.cn/kxyj/qwfb/")
        XCTAssertEqual(caict.tier, .primary)
        XCTAssertTrue(caict.isKnown)
        XCTAssertEqual(caict.domain, "caict.ac.cn")

        let cnnic = SourceTierCatalog.info(for: "https://www.cnnic.net.cn/n4/2026/")
        XCTAssertEqual(cnnic.tier, .primary)

        let association = SourceTierCatalog.info(for: "http://www.caam.org.cn/chn/4/cate_39/list_1.html")
        XCTAssertEqual(association.tier, .primary)
        XCTAssertEqual(association.domain, "caam.org.cn")
    }

    /// The tier-1 rule is "publishes the measurement it made", not "is famous
    /// and named like a research firm". These aggregate or analyse other
    /// people's figures, so promoting them would let a republished number
    /// certify itself.
    func testAggregatorsAndAnalystDesksAreNotTierOne() {
        for url in [
            "https://www.statista.com/statistics/1234/smartphone-sales-china/",
            "https://www.mordorintelligence.com/industry-reports/china-smartphone",
            "https://www.spglobal.com/marketintelligence/en/news-insights/latest-news-headlines",
        ] {
            let info = SourceTierCatalog.info(for: url)
            XCTAssertNotEqual(info.tier, .primary, url)
            XCTAssertFalse(info.isKnown, url)
        }
    }

    /// The tier-1 set must equal the reviewed list, not merely contain it.
    ///
    /// Every other test in this file asks "is domain X tier 1". That shape can
    /// never fail when a domain is *added*: I verified that putting
    /// `researchandmarkets.com` — a report reseller — into the tier-1 block left
    /// the whole suite green. Tier 1 changes what a report is allowed to
    /// conclude, so an addition has to be a conscious act with a test change
    /// next to it, not something a future edit can slip in.
    func testTierOneSetIsExactlyTheReviewedList() {
        let expected: Set<String> = [
            // Wire services and official newsrooms.
            "xinhuanet.com", "news.cn", "people.com.cn", "cctv.com",
            "chinanews.com.cn", "reuters.com", "apnews.com", "afp.com",
            "bbc.com", "bbc.co.uk", "who.int", "un.org",
            // Primary research houses that run their own measurement.
            "counterpointresearch.com", "idc.com", "canalys.com", "gartner.com",
            "omdia.com", "techinsights.com", "strategyanalytics.com",
            "trendforce.com", "gfk.com", "nielsen.com", "nielseniq.com",
            "circana.com", "kantar.com", "ipsos.com", "euromonitor.com",
            "forrester.com", "sensortower.com",
            "caict.ac.cn", "cnnic.net.cn", "questmobile.com.cn", "analysys.cn",
            "iresearch.com.cn", "ccidconsulting.com", "cinno.com.cn",
            "sigmaintell.com",
            // Associations whose tally is the number of record.
            "caam.org.cn", "cpcaauto.com",
        ]
        let actual = SourceTierCatalog.cataloguedDomains(at: .primary)
        XCTAssertEqual(
            actual, expected,
            "unexpected: \(actual.subtracting(expected).sorted()) · missing: \(expected.subtracting(actual).sorted())"
        )
    }

    func testUniversitySuffixIsTierTwo() {
        let university = SourceTierCatalog.info(for: "https://www.tsinghua.edu.cn/index.htm")
        XCTAssertEqual(university.tier, .major)
        XCTAssertTrue(university.isKnown)
        XCTAssertEqual(university.domain, "tsinghua.edu.cn")
    }

    func testInvalidURLFallsBackToUnknownIndustry() {
        let invalid = SourceTierCatalog.info(for: "not a url")
        XCTAssertEqual(invalid.tier, .industry)
        XCTAssertFalse(invalid.isKnown)
        XCTAssertEqual(invalid.domain, "")
    }
}
