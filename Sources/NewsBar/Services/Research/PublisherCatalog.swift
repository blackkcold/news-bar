import Foundation

/// Maps a registrable domain to the publisher that stands behind it.
///
/// The report validator counts *independent sources* to decide whether a claim
/// is corroborated. Counting domains overstates independence in two ways, and
/// both were found in this machine's stored reports:
///
/// - **One newsroom, two domains.** `bbc.com` and `bbc.co.uk` published the
///   same article under the same path (`/news/articles/cm15ekqvlezeo`), and
///   `news.cn` and `xinhuanet.com` are both Xinhua. A report citing both counted
///   them as two independent supporters.
/// - **Corroboration needs another newsroom, not another URL.** Two domains of
///   one publisher can share a single editorial decision, so counting them
///   twice lets one outlet satisfy the "two independent tier-1/2 domains"
///   threshold for a `confirmed` verdict on its own.
///
/// The key is a pure function of the domain, so nothing new is persisted:
/// records keep storing the registrable domain, and old reports read back
/// correctly without a schema change.
///
/// **What this deliberately does not do.** A republisher (TradingView, BigGo,
/// Yahoo, MyZaker) is a different publisher from the outlet whose story it
/// carries, and this table keys them to themselves. That is the honest answer
/// for the data this table receives — the upstream is only visible inside the
/// URL path, and guessing it would be the kind of heuristic the tier catalog
/// exists to avoid. It is a known gap, recorded here rather than papered over:
/// a report citing an outlet and its republisher still counts two.
enum PublisherCatalog {
    /// Domains that belong to one publisher, keyed by the key they collapse to.
    ///
    /// Only pairs verified against the publishers' own material. The list stays
    /// short on purpose: a wrong merge hides a real second source, which is
    /// worse than the double count it was meant to fix.
    ///
    /// `chinanews.com.cn` is deliberately absent even though it is a national
    /// wire service like Xinhua: it is China News Service (中新社), a *different*
    /// agency, and reports on this machine cite both side by side. Merging them
    /// would delete a genuinely independent source.
    ///
    /// `nielsen.com` is likewise absent from the NielsenIQ/GfK group: Nielsen
    /// sold its retail measurement business (which became NIQ) in 2021 and is a
    /// separate company today.
    private static let publisherByDomain: [String: String] = [
        // BBC: the international and UK editions serve the same articles.
        "bbc.com": "bbc",
        "bbc.co.uk": "bbc",

        // Xinhua: news.cn is the agency's news site, xinhuanet.com is its web
        // portal; both publish the same wire copy.
        "news.cn": "xinhua",
        "xinhuanet.com": "xinhua",

        // TechInsights acquired Strategy Analytics in 2022.
        "techinsights.com": "techinsights",
        "strategyanalytics.com": "techinsights",

        // NIQ and GfK completed their combination in 2023.
        "gfk.com": "nielseniq",
        "nielseniq.com": "nielseniq",

        // Sina: sina.com.cn and sina.cn are one newsroom's desktop and mobile
        // editions.
        "sina.com.cn": "sina",
        "sina.cn": "sina",
    ]

    /// One domain pair that was considered and rejected.
    ///
    /// `dfcfw.com` serves the PDFs behind eastmoney.com articles, so it looked
    /// like the same publisher. It is not: the files there are **listed-company
    /// filings** (`H2_AN…`) and **other brokers' research reports** (`H3_AP…`,
    /// watermarked to Eastmoney as a recipient). Eastmoney hosts them; it did
    /// not write them. Merging that key would delete a genuinely independent
    /// source — the filing issuer or the other broker — which is the same
    /// mistake this catalog exists to fix, in the opposite direction. The
    /// republisher rule in the type comment applies here too: a host is not an
    /// author.

    /// The publisher key for a registrable domain.
    ///
    /// Unknown domains key to themselves, so the mapping is a no-op for the
    /// overwhelming majority and only collapses the pairs above.
    static func publisher(for domain: String) -> String {
        let registrable = SourceTierCatalog.registrableDomain(domain)
        guard !registrable.isEmpty else { return domain }
        return publisherByDomain[registrable] ?? registrable
    }
}
