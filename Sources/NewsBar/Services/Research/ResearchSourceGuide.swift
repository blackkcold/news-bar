import Foundation

/// Where a topic's first-hand material lives, so the pass can spend one of its
/// search slots on that publisher instead of on a reprint of it.
///
/// Measured on this machine: 284 evidence rows from 80 reports held 53 rows
/// (18.7%) from a first- or second-tier source, and the five busiest domains
/// were all portal reprints (sohu 37, ifeng 25, sina 15, eastmoney 11,
/// netease 10). The engine already grades sources *after* the fact; this table
/// is the missing *before* step. It answers one question only: for this topic,
/// which publisher is worth one `site:` query?
///
/// Design rules, each paid for by a measurement:
///
/// - **Verified entries only.** Every domain below returned on-topic material
///   for its keyword class when queried live on 2026-12-02. An entry that is
///   plausible but has not been measured live stays out of the table (see
///   "Not in the table").
/// - **One target per topic, first keyword match wins.** One `site:` query is a
///   constant, not a budget knob: it can never widen spending.
/// - **No match returns nil.** A topic the table does not recognise keeps its
///   model-planned queries. Guessing a publisher for an unknown topic spends a
///   slot on a domain that probably has nothing.
/// - **The table cannot see page content.** It maps a keyword to a publisher
///   and nothing more. Which page of that publisher is worth reading is decided
///   by the gates in `ResearchPipeline`, never inferred from a keyword.
enum ResearchSourceGuide {

    /// One publisher and what it gives that a reprint cannot.
    struct Target: Sendable, Equatable {
        /// Registrable domain used with the `site:` operator.
        let domain: String
        /// What a reader gets from this publisher. Kept short; it is not shown
        /// in the report, only here to explain the rule.
        let purpose: String
        /// The language this publisher indexes under. A Chinese headline sent
        /// to an English-language site is a phrase search that matches nothing
        /// and returns a neighbour article instead; measured on
        /// `counterpointresearch.com`, where the Chinese query returned a
        /// shipment forecast rather than the Double-11 report the same site had
        /// published in English.
        let language: AppLanguage

        init(domain: String, purpose: String, language: AppLanguage = .zh) {
            self.domain = domain
            self.purpose = purpose
            self.language = language
        }
    }

    /// One-line kill switch for the whole mechanism. Turning this off restores
    /// the pre-targeting query plan exactly; nothing else reads the guide.
    static let isEnabled = true

    /// The topic title is clipped before it becomes a search query: a long
    /// headline plus a `site:` operator is a phrase search that matches
    /// nothing. 28 characters keeps the subject and drops the tail.
    static let maxTopicCharacters = 28

    /// English subjects need more room: 28 characters is four or five words,
    /// which is not enough to name an event. The cap still keeps the query a
    /// phrase rather than a paragraph.
    static let maxEnglishSubjectCharacters = 64

    static func target(for topic: String) -> Target? {
        guard isEnabled else { return nil }
        let text = topic.lowercased()
        for rule in rules where rule.keywords.contains(where: { containsKeyword($0, in: text) }) {
            return rule.target
        }
        return nil
    }

    /// `site:<domain> <subject>`.
    ///
    /// An English-language publisher gets the plan's own English phrasing when
    /// there is one, because a Chinese headline plus `site:` is a phrase search
    /// that returns the site's neighbouring articles. Every other publisher gets
    /// the headline itself, clipped, never rewritten: rewriting it would inject
    /// words the reader did not see into the one query whose results are quoted
    /// back to them.
    static func queryText(
        for topic: String,
        target: Target,
        englishSubject: String? = nil
    ) -> String {
        let subject: String
        if target.language == .en,
           let englishSubject,
           !englishSubject.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
            subject = clippedFlattened(englishSubject, max: maxEnglishSubjectCharacters)
        } else {
            subject = mainTopic(of: topic)
        }
        return "site:\(target.domain) \(subject)"
    }

    /// The subject portion of a guided query, with runs of whitespace folded to
    /// one space before clipping. A seed headline can carry a line break, and a
    /// newline inside a search query is not a phrase separator on every
    /// provider — it can make the query match nothing at all.
    static func mainTopic(of topic: String) -> String {
        clippedFlattened(topic, max: maxTopicCharacters)
    }

    static func clippedFlattened(_ text: String, max: Int) -> String {
        let flattened = text
            .split(whereSeparator: \.isWhitespace)
            .joined(separator: " ")
        guard flattened.count > max else { return flattened }
        return String(flattened.prefix(max))
    }

    /// The subject portion of a `site:` query: everything after the domain.
    ///
    /// The anchor gate must be evaluated against the language the query was
    /// issued in, not against the headline: a Chinese headline sent to an
    /// English publisher is replaced by the plan's English phrasing, and the
    /// returned page is English too. Comparing it with Chinese bigrams would
    /// reject every hit.
    static func subject(in query: String) -> String? {
        let trimmed = query.trimmingCharacters(in: .whitespacesAndNewlines)
        guard trimmed.lowercased().hasPrefix("site:") else { return nil }
        let rest = trimmed.dropFirst("site:".count)
        guard let space = rest.firstIndex(where: \.isWhitespace) else { return nil }
        let subject = rest[rest.index(after: space)...]
            .trimmingCharacters(in: .whitespacesAndNewlines)
        return subject.isEmpty ? nil : subject
    }

    /// Whether this publisher's useful pages look like articles (a slug or a
    /// page id). Statistics and box-office publishers are the exception: their
    /// front pages are the data (`/dashboard`, `/rankings/year`), so a
    /// container path there is content, not a section index.
    static func allowsContainerPath(_ domain: String) -> Bool {
        containerPathDomains.contains(domain.lowercased())
    }

    /// Substring match for CJK, word-boundary match for Latin.
    ///
    /// Substring matching on Latin keywords produced real misfires: `ppi`
    /// matched "shi**ppi**ng", `gdp` matched "**GDP**R". Chinese has no such
    /// ambiguity at two characters, and the Chinese rules rely on matching
    /// inside longer headlines ("金正恩抵达北京"), so those stay substrings.
    private static func containsKeyword(_ keyword: String, in text: String) -> Bool {
        guard keyword.unicodeScalars.allSatisfy({ $0.isASCII }) else {
            return text.contains(keyword)
        }
        var searchStart = text.startIndex
        while let range = text.range(of: keyword, range: searchStart..<text.endIndex) {
            let beforeOK = range.lowerBound == text.startIndex
                || !isASCIIAlphanumeric(text[text.index(before: range.lowerBound)])
            let afterOK = range.upperBound == text.endIndex
                || !isASCIIAlphanumeric(text[range.upperBound])
            if beforeOK, afterOK { return true }
            searchStart = text.index(after: range.lowerBound)
        }
        return false
    }

    private static func isASCIIAlphanumeric(_ character: Character) -> Bool {
        character.isASCII && (character.isLetter || character.isNumber)
    }

    // MARK: - Rules

    struct Rule: Sendable {
        let keywords: [String]
        let target: Target
    }

    /// Ordered: the first rule whose keyword appears wins. Politics comes first
    /// because its keywords are unambiguous nouns; statistics next; device
    /// before policy because "手机 补贴" is a market story, not a State Council
    /// one.
    ///
    /// Keywords that name a company but also an everyday object are deliberately
    /// absent: "小米" (millet), "苹果" (fruit), "三星" (the Sanxingdui site) sent
    /// real headlines to a phone publisher. So is bare "政策", which caught
    /// "苹果 App Store 抽成政策". A missed topic costs nothing; a wrong one
    /// costs a search slot and returns pages the gates then throw away.
    ///
    /// The eight official publishers added on 2026-12-02 were each fetched and
    /// read that day. The date after each domain is the page's own publication
    /// date, not the fetch date:
    /// - `pbc.gov.cn` — 金融统计数据、金融市场运行（含 A 股指数与成交），2026-11-20.
    /// - `nea.gov.cn` — 月度全社会用电量与装机，2026-11-23.
    /// - `miit.gov.cn` — 装备工业一司月度汽车工业运行情况，2026-11-11.
    /// - `cpcaauto.com` — 乘联分会月度全国乘用车市场分析（零售/批发/出口），2026-11-09.
    /// - `mem.gov.cn` — 月度全国自然灾害情况，2026-11-16.
    /// - `cma.gov.cn` — 重要天气与预警，2026-12-02.
    /// - `nhsa.gov.cn` — 药品目录与集采，2026-11-14.
    /// - `spb.gov.cn` — 月度邮政行业运行情况，2026-11-20.
    ///
    /// Yield, measured on this machine: of the 83 stored report topics that
    /// carry claims, the seven original rules match 15 (18%); the eight above
    /// raise that to 16 (19%). The limiting factor is the archive, not the
    /// table: archived topics are event headlines ("某公司发布新品"), not
    /// statistical headlines ("10 月全社会用电量"), so most carry no monthly
    /// bulletin to target. Entity-targeted official sites are a separate
    /// direction and are not part of this change.
    ///
    /// Not in the table, with the measured reason each is excluded:
    /// - `caac.gov.cn` (civil aviation): the monthly pages are PDF-only. Its
    ///   annual and quarterly news pages are readable HTML, so the domain is
    ///   excluded from a monthly keyword rule rather than from the table
    ///   outright.
    /// - `csrc.gov.cn` (securities regulation): its statistics are `.docx`
    ///   attachments, which `PageReader` cannot read.
    /// - `sse.com.cn` / `szse.cn` (exchange statistics): the tables are
    ///   JavaScript-rendered, so a plain fetch returns the shell without the
    ///   figures.
    /// - `caam.org.cn` (automobile manufacturers): the monthly analysis body is
    ///   a PNG and https fails, so there is no readable text to extract.
    /// - `nmpa.gov.cn` (drug regulation): returns HTTP 412 to a plain fetcher,
    ///   so the page never reaches `PageReader`.
    /// - `ceic.ac.cn` and `data.earthquake.cn`: return empty shells to a plain
    ///   fetcher; the data is filled in later by script.
    /// - `cninfo.com.cn` (company filings): the announcements are PDFs and
    ///   `PageReader` has no PDF branch, so the search succeeds and the page
    ///   cannot be read. A reliable source that cannot be read is not a source.
    /// - `reuters.com` / `bloomberg.com` / `ft.com`: mainstream wire, i.e. the
    ///   second tier this pass already reaches. Targeting them would spend a
    ///   slot to move no tier.
    static let rules: [Rule] = [
        Rule(
            keywords: [
                "访华", "国事访问", "会谈", "会见", "外交部", "记者会", "联合声明",
                "制裁", "总统", "首相", "总理", "大使", "峰会", "联合国",
                "北约", "白宫", "克里姆林宫", "外交", "抵达北京",
                "president", "summit", "diplomat", "sanction", "treaty",
            ],
            target: Target(domain: "fmprc.gov.cn", purpose: "会谈全文与记者会原话")
        ),
        Rule(
            keywords: [
                "统计局", "社零", "社会消费品零售", "居民消费价格", "cpi", "ppi",
                "gdp", "国内生产总值", "进出口", "外贸", "海关", "失业率", "人口",
                "国民经济", "工业增加值", "固定资产投资",
            ],
            target: Target(domain: "stats.gov.cn", purpose: "月度与季度统计表")
        ),
        Rule(
            keywords: [
                "商务部", "关税", "反倾销", "消费市场", "以旧换新", "出口管制",
                "贸易战",
            ],
            target: Target(domain: "mofcom.gov.cn", purpose: "发布会与商务数据")
        ),
        Rule(
            keywords: [
                "央行新规", "中国人民银行", "货币政策", "社会融资", "社融",
                "广义货币", "狭义货币", "lpr", "mlf", "公开市场操作", "金融统计数据",
            ],
            target: Target(domain: "pbc.gov.cn", purpose: "金融统计数据与金融市场运行")
        ),
        Rule(
            keywords: [
                "用电量", "全社会用电", "发电装机", "装机容量", "电力统计",
                "电力市场交易",
            ],
            target: Target(domain: "nea.gov.cn", purpose: "月度全社会用电量与装机")
        ),
        Rule(
            keywords: [
                "汽车产销", "汽车工业", "汽车出口",
                "新能源车产量", "新能源车销量", "新能源汽车产量", "新能源汽车销量",
            ],
            target: Target(domain: "miit.gov.cn", purpose: "月度汽车工业运行情况")
        ),
        Rule(
            keywords: ["乘用车零售", "乘用车批发", "乘联会", "乘联分会", "新能源乘用车"],
            target: Target(domain: "cpcaauto.com", purpose: "月度乘用车零售批发与出口")
        ),
        Rule(
            keywords: ["自然灾害", "灾情", "受灾", "应急管理部", "救灾"],
            target: Target(domain: "mem.gov.cn", purpose: "月度全国自然灾害情况")
        ),
        Rule(
            keywords: [
                "中央气象台", "台风", "暴雨", "强对流", "寒潮预警", "气象预警",
                "高温预警", "暴雪预警",
            ],
            target: Target(domain: "cma.gov.cn", purpose: "重要天气与气象预警")
        ),
        Rule(
            keywords: ["药品集采", "耗材集采", "国家集采", "中选结果", "医保目录", "药品目录", "谈判药品", "新增药品"],
            target: Target(domain: "nhsa.gov.cn", purpose: "药品目录与集中采购结果")
        ),
        Rule(
            keywords: [
                "快递业务量", "邮政行业运行情况", "寄递业务量", "快递业务收入",
            ],
            target: Target(domain: "spb.gov.cn", purpose: "月度邮政行业运行情况")
        ),
        Rule(
            keywords: [
                "手机", "智能手机", "手机销量", "出货量", "激活量", "折叠屏",
                "市场份额", "smartphone",
            ],
            target: Target(
                domain: "counterpointresearch.com",
                purpose: "手机出货与份额",
                language: .en
            )
        ),
        Rule(
            keywords: ["国务院", "国常会", "常务会议", "国新办", "发改委", "补贴"],
            target: Target(domain: "gov.cn", purpose: "国务院政策与发布会")
        ),
        Rule(
            keywords: ["票房", "排片", "观影人次", "首日票房", "预售票房"],
            target: Target(domain: "piaofang.maoyan.com", purpose: "票房与排片数据")
        ),
        Rule(
            keywords: [
                "发布会", "新品", "iphone", "召回", "售后", "系统更新", "固件",
            ],
            target: Target(domain: "ithome.com", purpose: "厂商声明与售后变更")
        ),
    ]

    /// Publishers whose front pages are the data rather than an index of
    /// articles. Measured: `piaofang.maoyan.com/dashboard` and
    /// `/rankings/year` are the box-office tables themselves, and an
    /// article-shaped-path rule would throw them away.
    private static let containerPathDomains: Set<String> = ["piaofang.maoyan.com"]
}
