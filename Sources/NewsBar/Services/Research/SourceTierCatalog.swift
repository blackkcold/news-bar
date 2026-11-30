import Foundation

struct SourceTierInfo: Codable, Hashable, Sendable {
    let tier: SourceTier
    /// `false` for an unknown domain, which is tier 3 by default and may not
    /// single-handedly support a "confirmed" verdict.
    let isKnown: Bool
    /// Registrable domain (eTLD+1) used for independence counting.
    let domain: String
}

/// Static, conservative source tier catalog. It is intentionally small and
/// data-only: unknown domains stay tier 3 (`isKnown == false`) rather than
/// being promoted or demoted by heuristics.
///
/// **Inclusion rule for tier 1.** Tier 1 is reserved for sources that publish
/// the number themselves, not a retelling of someone else's number. Four kinds
/// qualify:
///
/// 1. a first party — the company, ministry or court the event is about;
/// 2. a wire service;
/// 3. a **primary research house that conducts the measurement it publishes**;
/// 4. an **industry association whose tally is the count everyone quotes**.
///
/// The third kind was added because a smartphone sales figure originates at
/// Counterpoint or IDC. An unlisted domain defaults to tier 3, and
/// `buildClaims` only grants a `supports` status when at least one tier-1/2
/// domain backs the claim — so a claim resting on that measurement alone stayed
/// `unclear`, and a report whose claims all rested on it could never leave
/// `unverified`, however well sourced. The reader was being told that a
/// first-hand measurement is as weak as a reblog of it. (A report that also
/// cited independent tier-1/2 outlets could still verify before this change;
/// the gap was specific to evidence that was first-hand but uncatalogued.)
///
/// The fourth kind is narrower than it sounds and is **not** "official data".
/// Vehicle sales have no regulator table; the passenger-car association's tally
/// is what every outlet quotes, and CAAM holds a state-granted statistics remit.
/// Both collect figures **reported by their member manufacturers**, so they are
/// the authoritative tally, not a measurement — the tier says "this is the
/// number of record", not "this was measured independently". Treating them as
/// tier 1 is a claim about provenance, and the note here is what keeps a future
/// reader from upgrading any trade body on the same reasoning.
///
/// **The grading is per domain, not per page.** This table cannot tell a
/// research house's own report from a product page or a press-release index on
/// the same host, and the tier is read from the requested URL before any
/// redirect. That is a deliberate approximation: the alternative is guessing
/// the page's nature from its text, which is exactly the kind of heuristic this
/// catalog exists to avoid. It costs accuracy in one direction only — a weak
/// page on a strong domain — so the catalog stays short rather than broad.
///
/// A research house is listed only when the figures it publishes are
/// predominantly its own panel, survey or channel check. Houses that mostly
/// compile other people's numbers stay out even though several of them also run
/// some primary work: Statista and Mordor both describe primary panels
/// alongside secondary aggregation, and grading the whole domain tier 1 would
/// certify their aggregated figures too. A commercial bank's research desk
/// stays out as well — it analyses public filings rather than measuring.
enum SourceTierCatalog {
    static func info(for url: String) -> SourceTierInfo {
        guard let host = URL(string: url.trimmingCharacters(in: .whitespacesAndNewlines))?.host,
              !host.isEmpty else {
            return SourceTierInfo(tier: .industry, isKnown: false, domain: "")
        }
        return info(forHost: host)
    }

    static func info(forHost host: String) -> SourceTierInfo {
        let hostKey = normalizedHost(host)
        guard !hostKey.isEmpty else {
            return SourceTierInfo(tier: .industry, isKnown: false, domain: "")
        }

        let domain = registrableDomain(hostKey)
        if let tier = knownTiers[hostKey] ?? knownTiers[domain] {
            return SourceTierInfo(tier: tier, isKnown: true, domain: domain)
        }
        if hasSuffix(hostKey, ".gov.cn") || hasSuffix(hostKey, ".gov") || hasSuffix(hostKey, ".mil") {
            return SourceTierInfo(tier: .primary, isKnown: true, domain: domain)
        }
        if hasSuffix(hostKey, ".edu.cn") || hasSuffix(hostKey, ".edu") || hasSuffix(hostKey, ".ac.uk") {
            return SourceTierInfo(tier: .major, isKnown: true, domain: domain)
        }
        return SourceTierInfo(tier: .industry, isKnown: false, domain: domain)
    }

    /// Every domain the table names explicitly, at the given tier.
    ///
    /// Exposed for one purpose: a test that asserts the tier-1 set equals an
    /// expected list. A forward test ("these domains are tier 1") cannot catch
    /// the failure that actually matters here — someone adding a plausible
    /// sounding aggregator to the table, which changes grading while every
    /// existing assertion stays green. Verified: adding
    /// `researchandmarkets.com` to tier 1 passed the whole suite before this
    /// accessor existed.
    static func cataloguedDomains(at tier: SourceTier) -> Set<String> {
        Set(knownTiers.compactMap { $0.value == tier ? $0.key : nil })
    }

    /// eTLD+1 approximation with a small multi-part suffix table. IP addresses
    /// and single-label hosts are returned unchanged.
    static func registrableDomain(_ host: String) -> String {
        let cleaned = normalizedHost(host)
        guard !cleaned.isEmpty, !cleaned.contains(":") else { return cleaned }
        if cleaned.range(of: #"^\d{1,3}(\.\d{1,3}){3}$"#, options: .regularExpression) != nil {
            return cleaned
        }
        let labels = cleaned.split(separator: ".").map(String.init)
        guard labels.count > 2 else { return cleaned }
        let lastTwo = labels.suffix(2).joined(separator: ".")
        if multiPartSuffixes.contains(lastTwo) {
            return labels.suffix(3).joined(separator: ".")
        }
        return lastTwo
    }

    private static func normalizedHost(_ host: String) -> String {
        var value = host
            .trimmingCharacters(in: .whitespacesAndNewlines)
            .lowercased()
        while value.hasSuffix(".") { value.removeLast() }
        if value.hasPrefix("www.") { value.removeFirst(4) }
        return value
    }

    private static func hasSuffix(_ host: String, _ suffix: String) -> Bool {
        host == String(suffix.dropFirst()) || host.hasSuffix(suffix)
    }

    private static let multiPartSuffixes: Set<String> = [
        "com.cn", "net.cn", "org.cn", "gov.cn", "edu.cn", "ac.cn",
        "co.uk", "org.uk", "ac.uk", "gov.uk",
        "co.jp", "ne.jp", "or.jp",
        "com.hk", "com.tw", "com.au", "co.nz", "com.sg", "co.kr",
        "com.br", "com.mx",
    ]

    private static let knownTiers: [String: SourceTier] = [
        // Tier 1 — first-party / wire services
        "xinhuanet.com": .primary,
        "news.cn": .primary,
        "people.com.cn": .primary,
        "cctv.com": .primary,
        "chinanews.com.cn": .primary,
        "reuters.com": .primary,
        "apnews.com": .primary,
        "afp.com": .primary,
        "bbc.com": .primary,
        "bbc.co.uk": .primary,
        "who.int": .primary,
        "un.org": .primary,

        // Tier 1 — primary research houses. These conduct the panel, survey or
        // channel check that produces the number, so a report citing them is
        // citing the measurement rather than a retelling of it. Ranked here
        // rather than at tier 3 because an unknown domain defaults to tier 3,
        // and a smartphone sales figure from Counterpoint was being graded the
        // same as a blog post quoting Counterpoint.
        "counterpointresearch.com": .primary,
        "idc.com": .primary,
        "canalys.com": .primary,
        "gartner.com": .primary,
        "omdia.com": .primary,
        "techinsights.com": .primary,
        "strategyanalytics.com": .primary,
        "trendforce.com": .primary,
        "gfk.com": .primary,
        "nielsen.com": .primary,
        "nielseniq.com": .primary,
        "circana.com": .primary,
        "kantar.com": .primary,
        "ipsos.com": .primary,
        "euromonitor.com": .primary,
        "forrester.com": .primary,
        "sensortower.com": .primary,
        // Chinese equivalents. CAICT and CNNIC are the official measurement
        // bodies for telecom and internet statistics; the rest run their own
        // consumer panels. `caict.ac.cn` in particular could not have been
        // caught by the suffix rules at all: those cover `.edu.cn`, `.edu` and
        // `.ac.uk` but not `.ac.cn`, so an official telecom research institute
        // was graded as an unknown domain before this entry.
        "caict.ac.cn": .primary,
        "cnnic.net.cn": .primary,
        "questmobile.com.cn": .primary,
        "analysys.cn": .primary,
        "iresearch.com.cn": .primary,
        "ccidconsulting.com": .primary,
        "cinno.com.cn": .primary,
        "sigmaintell.com": .primary,

        // Tier 1 — industry associations whose tally is the number of record.
        // For vehicle sales there is no regulator table; the association's count
        // is what every outlet quotes. Read this as provenance, not quality:
        // both bodies collect figures **reported by their member
        // manufacturers**, so what is recorded here is "the authoritative
        // tally", never "independently measured". CPCA (乘联会) is a
        // professional association whose members report voluntarily; CAAM
        // (中汽协) holds a state-granted statistics remit, and its figures are
        // wholesale volumes reported by makers. Neither publishes an official
        // regulatory number, so nothing in the UI may call them 官方数据.
        "caam.org.cn": .primary,
        "cpcaauto.com": .primary,

        // Deliberately not tier 1, though each is large and named like a
        // research firm. `statista.com` and `mordorintelligence.com` do run
        // primary panels, but a large share of what they publish is compiled
        // from other houses, and a domain-level entry would certify those
        // compiled numbers too. `ihsmarkit.com` / `spglobal.com` are excluded
        // on a different ground: they genuinely do measure (PMI is a panel
        // survey with a published methodology, and S&P Global Mobility
        // publishes registrations for 150+ countries), but the domains are
        // financial-information and index businesses first, and a report cited
        // from them is far more often a price or an analyst note than a
        // measurement. Note the tension this leaves with `omdia.com`, which is
        // the former IHS Markit technology-research business: there the
        // published output is predominantly its own channel check, so the
        // domain qualifies even though its former parent does not.
        //
        // The bar is what the domain predominantly publishes, not whether it
        // has ever run a survey.

        // Tier 2 — major national / metropolitan outlets
        "thepaper.cn": .major,
        "caixin.com": .major,
        "yicai.com": .major,
        "jiemian.com": .major,
        "infzm.com": .major,
        "nytimes.com": .major,
        "wsj.com": .major,
        "theguardian.com": .major,
        "ft.com": .major,
        "bloomberg.com": .major,
        "economist.com": .major,
        "scmp.com": .major,
        "cnn.com": .major,
        "npr.org": .major,

        // Tier 3 — industry / vertical media (known, but not tier 1–2)
        "36kr.com": .industry,
        "ithome.com": .industry,
        "huxiu.com": .industry,
        "pingwest.com": .industry,
        "geekpark.net": .industry,
        "tmtpost.com": .industry,
        "leiphone.com": .industry,
        "sohu.com": .industry,
        "sina.com.cn": .industry,
        "163.com": .industry,
        "qq.com": .industry,
        "ifeng.com": .industry,
        "theverge.com": .industry,
        "techcrunch.com": .industry,
        "wired.com": .industry,
        "arstechnica.com": .industry,

        // Tier 4 — social, aggregators, self-media
        "weibo.com": .social,
        "weibo.cn": .social,
        "zhihu.com": .social,
        "baidu.com": .social,
        "toutiao.com": .social,
        "douyin.com": .social,
        "bilibili.com": .social,
        "xiaohongshu.com": .social,
        "douban.com": .social,
        "x.com": .social,
        "twitter.com": .social,
        "facebook.com": .social,
        "instagram.com": .social,
        "reddit.com": .social,
        "youtube.com": .social,
        // Exact-host override: registrable domain is qq.com, which is tier 3.
        "mp.weixin.qq.com": .social,
    ]
}
