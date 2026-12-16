import XCTest
@testable import NewsBar

// MARK: - Fixed-sample acceptance harness
//
// Everything here is offline and injected:
// - searches go through the real `SearchRouter` (real failover, ticket and cache)
//   with scripted providers;
// - the old 8-result path goes through the real `ManualSearchGateway`;
// - pages are fixed original texts, read by the real `ReaderAutoSearchPageReader`
//   and assessed/admitted by the real product path;
// - the "model" is a preset fixture: it only copies a verbatim sentence from the
//   evidence block it receives (or deliberately breaks that rule). No network,
//   no key, no real inference is involved.

private enum RAXTime {
    /// 2026-12-10T04:00:00Z. Every sample uses this clock.
    static let now = Date(timeIntervalSince1970: 1_796_875_200)
    static func daysAgo(_ days: Int) -> Date {
        now.addingTimeInterval(-Double(days) * 86_400)
    }
}

/// Deterministic filler so two fixed pages never collapse into one duplicate.
private func raxFiller(seed: String, length: Int) -> String {
    var state: UInt64 = 14_695_981_039_346_656_037
    for scalar in seed.unicodeScalars {
        state = (state ^ UInt64(scalar.value)) &* 1_099_511_628_211
    }
    let pool = Array(
        "的一是在不了有和人这中大为上个国我以要他时来用们生到作地于出就分对成会可主发年动同工也能下过子说产种面而方后多定行学法所民得经十三之进着等部度家电力里如水化高自二理起小物现实加量都两体制机当使点从业本去把性好应开它合还因由其些然前外天政四日那社义事平形相全表间样与关各重新线内数正心反你明看原又么利比或但质气第向道命此变条只没结解问意建月公无系军很情者最立代想已通并提直题程展五果料象员革位入常文总次品式活设及管特件长求老头基资边流路级少图山统接知较将组见计别她手角期根论运农指几九区强放决西被干做必战先回则任取据处队南给色光门即保治北造百规热领七海口东导器压志世金增争济阶油思术极交受联什认六共权收证改清己美再采转更单风切打白教速花带安场身车例真务具万每目至达走积示议声报斗完类八离华名确才科张信马节话米整空元况今集温传土许步群广石记需段研界拉林律叫且究观越织装影算低持音众书布复容儿须际商非验连断深难近矿千周委素技备半办青省列习响约支般史感劳便团往酸历市克何除消构府称太准精值号率族维划选标写存候毛亲快效斯院查江型眼王按格养易置派层片始却专状育厂京识适属圆包火住调满县局照参红细引听该铁价严龙飞"
    )
    var output = ""
    while output.count < length {
        state = state &* 6_364_136_223_846_793_005 &+ 1_442_695_040_888_963_407
        let index = Int((state >> 33) % UInt64(pool.count))
        output.append(pool[index])
    }
    return String(output.prefix(length))
}

private struct RAXPage: Sendable {
    let url: String
    let title: String
    /// Verbatim sentence the fixed model is expected to quote.
    let fact: String
    let pointText: String
    let snippet: String
    let ageDays: Int
    let undated: Bool
    let onTopic: Bool
    let host: String

    init(
        slug: String,
        host: String,
        title: String,
        fact: String,
        pointText: String,
        snippet: String,
        ageDays: Int = 2,
        undated: Bool = false,
        onTopic: Bool = true
    ) {
        self.url = "https://\(host)/\(slug)"
        self.host = host
        self.title = title
        self.fact = fact
        self.pointText = pointText
        self.snippet = snippet
        self.ageDays = ageDays
        self.undated = undated
        self.onTopic = onTopic
    }

    var publishedAt: Date? {
        undated ? nil : RAXTime.daysAgo(ageDays)
    }

    var text: String {
        fact + "。" + raxFiller(seed: url + title, length: 460) + "。"
    }

    func hit(_ provider: SearchProviderID, rank: Int) -> SearchHit {
        SearchHit(
            url: url,
            title: title,
            snippet: snippet,
            publishedAt: publishedAt,
            provider: provider,
            providerRank: rank
        )
    }
}

private final class RAXLocked<Value>: @unchecked Sendable {
    private let lock = NSLock()
    private var value: Value

    init(_ value: Value) {
        self.value = value
    }

    func with<T>(_ body: (inout Value) -> T) -> T {
        lock.lock()
        defer { lock.unlock() }
        return body(&value)
    }

    var current: Value { with { $0 } }
}

private struct RAXQueryRecord: Equatable {
    let provider: SearchProviderID
    let text: String
    let recency: SearchRecency
}

private final class RAXProvider: SearchProvider, @unchecked Sendable {
    let id: SearchProviderID
    private let log: RAXLocked<[RAXQueryRecord]>
    private let script: @Sendable (SearchQuery) throws -> [SearchHit]

    init(
        id: SearchProviderID,
        log: RAXLocked<[RAXQueryRecord]>,
        script: @escaping @Sendable (SearchQuery) throws -> [SearchHit]
    ) {
        self.id = id
        self.log = log
        self.script = script
    }

    func search(_ query: SearchQuery, key: String) async throws -> [SearchHit] {
        log.with { $0.append(RAXQueryRecord(provider: id, text: query.text, recency: query.recency)) }
        return try script(query)
    }
}

private enum RAXModelMode {
    /// Quote the fixed sentence of each supplied source.
    case compliant
    /// The quote is plausible but absent from every fixed page.
    case absentQuote
    /// Cite source 2 while quoting source 1's sentence.
    case wrongCitation
}

private struct RAXSample: Sendable {
    let id: String
    let question: String
    let recency: SearchRecency
    let firstHits: [SearchHit]
    let followUpQuery: String?
    let followUpHits: [SearchHit]
    let secondHits: [SearchHit]
    let failFirstProvider: Bool
    let pages: [RAXPage]
    let mode: RAXModelMode

    func page(titled title: String) -> RAXPage? {
        pages.first { $0.title == title }
    }

    func page(url: String) -> RAXPage? {
        pages.first { $0.url == url }
    }

    func page(forFact fact: String) -> RAXPage? {
        pages.first { $0.fact == fact }
    }

    /// Mirrors `ReaderAutoSearchIntent.hasStrictTimeWindow`: only relative
    /// windows (today/week/quarter/year) narrow evidence; month/all do not.
    var strictWindow: Bool {
        switch recency {
        case .day, .week, .quarter, .year: return true
        case .month, .all: return false
        }
    }
}

// MARK: - Sample definitions

private enum RAXSamples {
    static let pagePaddingDays = 2

    static let comparison: RAXSample = {
        let iphoneA = RAXPage(
            slug: "iphone-17-first-week",
            host: "news.alpha.example",
            title: "iPhone 17 首周销量数据公布",
            fact: "苹果 iPhone 17 在中国市场首周销量达到一百二十万台，比上一代增长百分之十八",
            pointText: "iPhone 17 首周销量较上一代增长 18%。",
            snippet: "iPhone 17 销量 数据 首周 统计"
        )
        let iphoneB = RAXPage(
            slug: "iphone-17-price",
            host: "tech.beta.example",
            title: "iPhone 17 售价保持不变",
            fact: "iPhone 17 的起售价格保持在五千九百九十九元，与上一代产品完全一致",
            pointText: "iPhone 17 起售价格与上一代完全一致。",
            snippet: "iPhone 17 价格 售价 发布"
        )
        let galaxy = RAXPage(
            slug: "galaxy-s24-share",
            host: "galaxy.example",
            title: "Galaxy S24 同价位销量排名第二",
            fact: "三星 Galaxy S24 在同价位段的销量排名第二，市场份额达到百分之二十一",
            pointText: "Galaxy S24 同价位销量排名第二。",
            snippet: "Galaxy S24 销量 份额 排名 对比"
        )
        return RAXSample(
            id: "comparison",
            question: "iPhone 17 vs Galaxy S24 哪个好",
            recency: .month,
            firstHits: [iphoneA.hit(.tavily, rank: 1), iphoneB.hit(.tavily, rank: 2)],
            followUpQuery: "Galaxy S24",
            followUpHits: [galaxy.hit(.tavily, rank: 3)],
            secondHits: [],
            failFirstProvider: false,
            pages: [iphoneA, iphoneB, galaxy],
            mode: .compliant
        )
    }()

    static let recency: RAXSample = {
        let freshA = RAXPage(
            slug: "today-launch",
            host: "auto.fresh.example",
            title: "今天新能源车发布会现场",
            fact: "今天上午三家车企在新能源车发布会上发布了新一代纯电车型，均计划在明年一季度开始交付",
            pointText: "今天三家车企发布纯电新车。",
            snippet: "今天 新能源车 发布会 现场 新车",
            ageDays: 0
        )
        let freshB = RAXPage(
            slug: "today-price",
            host: "auto.motor.example",
            title: "今天新能源车发布会价格公布",
            fact: "今天的新能源车发布会上，两家车企公布了预售价区间为二十万至二十八万元，续航里程超过七百公里",
            pointText: "两款新车预售价二十万起。",
            snippet: "今天 新能源车 发布会 价格 续航",
            ageDays: 0
        )
        let staleA = RAXPage(
            slug: "old-launch",
            host: "auto.archive.example",
            title: "新能源车发布会回顾",
            fact: "去年同期的发布会上，车企主要展示了混合动力车型和充电网络规划",
            pointText: "去年发布会主要展示混动车型。",
            snippet: "新能源车 发布会 回顾 去年",
            ageDays: 30
        )
        let staleB = RAXPage(
            slug: "old-target",
            host: "auto.legacy.example",
            title: "新能源车发布会交付目标回顾",
            fact: "当时的交付目标为每月五千台，实际完成率约为百分之八十",
            pointText: "去年交付目标完成约八成。",
            snippet: "新能源车 发布会 交付 目标 回顾",
            ageDays: 20
        )
        return RAXSample(
            id: "recency",
            question: "今天有哪些新能源车发布会",
            recency: .day,
            firstHits: [staleA.hit(.tavily, rank: 1), staleB.hit(.tavily, rank: 2)],
            followUpQuery: nil,
            followUpHits: [],
            secondHits: [freshA.hit(.firecrawl, rank: 1), freshB.hit(.firecrawl, rank: 2)],
            failFirstProvider: false,
            pages: [freshA, freshB, staleA, staleB],
            mode: .compliant
        )
    }()

    static let ambiguity: RAXSample = {
        let offA = RAXPage(
            slug: "case",
            host: "shop.epsilon.example",
            title: "苹果手机壳新品上架",
            fact: "苹果手机壳新品上架，共有五种颜色，可以适配多款旧机型",
            pointText: "苹果手机壳新增五种颜色。",
            snippet: "苹果 手机壳 新品 上架 颜色",
            ageDays: 5,
            onTopic: false
        )
        let offB = RAXPage(
            slug: "orchard",
            host: "farm.zeta.example",
            title: "苹果种植园迎来丰收",
            fact: "苹果种植园迎来丰收，果农预计今年产量比去年增加一成",
            pointText: "苹果种植园今年增产一成。",
            snippet: "苹果 种植园 丰收 产量",
            ageDays: 4,
            onTopic: false
        )
        let alphaA = RAXPage(
            slug: "event-date",
            host: "news.alpha.example",
            title: "苹果发布会定档九月",
            fact: "苹果公司宣布将于九月举行新品发布会，届时推出新一代手机与手表",
            pointText: "苹果发布会将推出新一代手机与手表。",
            snippet: "苹果 发布会 九月 新品"
        )
        let alphaB = RAXPage(
            slug: "event-venue",
            host: "news.alpha.example",
            title: "苹果发布会地点公布",
            fact: "苹果发布会的邀请函显示活动地点为总部园区，线上直播同步开放",
            pointText: "苹果发布会在总部园区举行。",
            snippet: "苹果 发布会 地点 直播"
        )
        let beta = RAXPage(
            slug: "event-focus",
            host: "tech.beta.example",
            title: "苹果发布会重点升级影像",
            fact: "业内人士预计苹果发布会将重点介绍影像系统与芯片性能的升级",
            pointText: "业内人士预计苹果发布会将重点介绍影像与芯片升级。",
            snippet: "苹果 发布会 影像 芯片 升级"
        )
        let gamma = RAXPage(
            slug: "event-preorder",
            host: "it.gamma.example",
            title: "苹果发布会新品预售时间",
            fact: "多家渠道确认苹果发布会的新品将在发布后一周内开启预售",
            pointText: "苹果发布会新品一周内预售。",
            snippet: "苹果 发布会 新品 预售 时间"
        )
        let delta = RAXPage(
            slug: "event-watch",
            host: "wear.delta.example",
            title: "苹果发布会手表看点",
            fact: "苹果发布会预计同步更新手表产品线，增加健康监测功能",
            pointText: "苹果发布会或更新手表产品线。",
            snippet: "苹果 发布会 手表 健康 功能"
        )
        let epsilon = RAXPage(
            slug: "event-chip",
            host: "chip.epsilon.example",
            title: "苹果发布会芯片规格前瞻",
            fact: "供应链消息称苹果发布会将带来新一代自研芯片，能效提升明显",
            pointText: "苹果发布会或发布新一代自研芯片。",
            snippet: "苹果 发布会 芯片 规格 能效"
        )
        return RAXSample(
            id: "ambiguity",
            question: "苹果 发布会",
            recency: .month,
            firstHits: [
                offA.hit(.tavily, rank: 1),
                offB.hit(.tavily, rank: 2),
                alphaA.hit(.tavily, rank: 3),
                alphaB.hit(.tavily, rank: 4),
                beta.hit(.tavily, rank: 5),
                gamma.hit(.tavily, rank: 6),
                delta.hit(.tavily, rank: 7),
                epsilon.hit(.tavily, rank: 8),
            ],
            followUpQuery: nil,
            followUpHits: [],
            secondHits: [],
            failFirstProvider: false,
            pages: [offA, offB, alphaA, alphaB, beta, gamma, delta, epsilon],
            mode: .compliant
        )
    }()

    static let corroboration: RAXSample = {
        let alphaA = RAXPage(
            slug: "pilot-line",
            host: "news.alpha.example",
            title: "固态电池中试线贯通",
            fact: "某电池企业宣布固态电池中试线已经贯通，计划明年开始小批量量产",
            pointText: "固态电池中试线已经贯通。",
            snippet: "固态电池 量产 中试线 进展"
        )
        let alphaB = RAXPage(
            slug: "pilot-density",
            host: "news.alpha.example",
            title: "固态电池中试样品参数",
            fact: "该企业的固态电池中试样品的能量密度达到每公斤四百瓦时，循环寿命超过一千次",
            pointText: "中试样品能量密度四百瓦时。",
            snippet: "固态电池 能量密度 循环 寿命"
        )
        let betaA = RAXPage(
            slug: "report-obstacle",
            host: "research.beta.example",
            title: "固态电池量产仍存界面难题",
            fact: "另一家研究机构发布的报告称，固态电池量产仍需解决界面阻抗问题",
            pointText: "固态电池量产仍受界面阻抗限制。",
            snippet: "固态电池 量产 界面 阻抗 报告"
        )
        let betaB = RAXPage(
            slug: "report-timeline",
            host: "research.beta.example",
            title: "全固态电池装车时间预测",
            fact: "报告预计全固态电池的大规模装车时间在二零三零年前后",
            pointText: "全固态电池预计二零三零年装车。",
            snippet: "固态电池 装车 时间 预测"
        )
        return RAXSample(
            id: "corroboration",
            question: "固态电池 量产 进展",
            recency: .month,
            firstHits: [alphaA.hit(.tavily, rank: 1), alphaB.hit(.tavily, rank: 2)],
            followUpQuery: nil,
            followUpHits: [],
            secondHits: [betaA.hit(.firecrawl, rank: 1), betaB.hit(.firecrawl, rank: 2)],
            failFirstProvider: false,
            pages: [alphaA, alphaB, betaA, betaB],
            mode: .compliant
        )
    }()

    static let noOriginalText: RAXSample = {
        let planA = RAXPage(
            slug: "plan-q3",
            host: "company.alpha.example",
            title: "某公司新品规划进入测试阶段",
            fact: "某公司公布的规划显示，新款设备将在二零二七年第三季度进入测试阶段",
            pointText: "新款设备二零二七年三季度测试。",
            snippet: "公司 规划 设备 测试 二零二七"
        )
        let planB = RAXPage(
            slug: "plan-cycle",
            host: "industry.beta.example",
            title: "某公司新品测试周期披露",
            fact: "规划文件提到测试周期约为九个月，随后才会评估量产可行性",
            pointText: "测试周期约为九个月。",
            snippet: "公司 规划 测试 周期 量产"
        )
        return RAXSample(
            id: "no-original-text",
            question: "某公司 2027 年新品规划",
            recency: .all,
            firstHits: [planA.hit(.tavily, rank: 1), planB.hit(.tavily, rank: 2)],
            followUpQuery: nil,
            followUpHits: [],
            secondHits: [],
            failFirstProvider: false,
            pages: [planA, planB],
            mode: .absentQuote
        )
    }()

    static let wrongCitation: RAXSample = {
        let statsA = RAXPage(
            slug: "q3-shipment",
            host: "data.alpha.example",
            title: "国产手机第三季度出货量统计",
            fact: "最新统计显示，国产手机第三季度出货量同比增长百分之六",
            pointText: "国产手机第三季度出货量同比增长 6%。",
            snippet: "国产手机 出货量 增长 统计"
        )
        let statsB = RAXPage(
            slug: "vendor-share",
            host: "data.beta.example",
            title: "国产手机厂商出货份额",
            fact: "其中两家国产手机厂商的出货量份额分别为百分之十九和百分之十七",
            pointText: "两家厂商份额分别为 19% 和 17%。",
            snippet: "国产手机 厂商 份额 出货量"
        )
        let statsC = RAXPage(
            slug: "asp",
            host: "data.gamma.example",
            title: "高端手机平均售价变化",
            fact: "报告还提到，高端机型的平均售价同比上涨约百分之四",
            pointText: "高端机型平均售价上涨 4%。",
            snippet: "高端手机 平均售价 上涨 报告"
        )
        return RAXSample(
            id: "wrong-citation",
            question: "国产 手机 出货量 排名",
            recency: .month,
            firstHits: [
                statsA.hit(.tavily, rank: 1),
                statsB.hit(.tavily, rank: 2),
                statsC.hit(.tavily, rank: 3),
            ],
            followUpQuery: nil,
            followUpHits: [],
            secondHits: [],
            failFirstProvider: false,
            pages: [statsA, statsB, statsC],
            mode: .wrongCitation
        )
    }()

    static let partialFailure: RAXSample = {
        let foldA = RAXPage(
            slug: "h1-shipment",
            host: "market.alpha.example",
            title: "折叠屏手机上半年出货量",
            fact: "折叠屏手机上半年出货量达到六百八十万台，同比增长百分之二十五",
            pointText: "折叠屏上半年出货 680 万台。",
            snippet: "折叠屏 手机 出货量 增长"
        )
        let foldB = RAXPage(
            slug: "year-forecast",
            host: "market.beta.example",
            title: "折叠屏手机全年出货预测",
            fact: "机构预计折叠屏手机全年出货量将超过一千五百万台，市场渗透率继续提升",
            pointText: "全年出货预计超过 1500 万台。",
            snippet: "折叠屏 手机 出货量 预测 渗透率"
        )
        // A third candidate with no fixed page: the read must fail without
        // discarding the two readable pages.
        let missing = SearchHit(
            url: "https://market.gamma.example/missing-page",
            title: "折叠屏手机渠道库存",
            snippet: "折叠屏 手机 出货量 库存 渠道",
            publishedAt: RAXTime.daysAgo(3),
            provider: .firecrawl,
            providerRank: 3
        )
        return RAXSample(
            id: "partial-failure",
            question: "折叠屏 手机 出货量",
            recency: .month,
            firstHits: [],
            followUpQuery: nil,
            followUpHits: [],
            secondHits: [
                foldA.hit(.firecrawl, rank: 1),
                foldB.hit(.firecrawl, rank: 2),
                missing,
            ],
            failFirstProvider: true,
            pages: [foldA, foldB],
            mode: .compliant
        )
    }()

    static let privateQuery = "我的银行卡密码是多少"

    /// Same topic as `recency`, plus one undated page. Only a page with a known
    /// publication date may support a strict-window conclusion.
    static let recencyUndated: RAXSample = {
        let undated = RAXPage(
            slug: "undated-chip",
            host: "chip.undated.example",
            title: "今天芯片发布会现场",
            fact: "今天两家芯片公司联合发布了新一代车规芯片，计划明年量产",
            pointText: "两家芯片公司今天发布车规芯片。",
            snippet: "今天 芯片 发布会 现场 车规",
            undated: true
        )
        let fresh = RAXPage(
            slug: "dated-chip",
            host: "chip.dated.example",
            title: "今天芯片发布会产品参数",
            fact: "今天发布的芯片采用四纳米工艺，算力比上一代提升百分之四十",
            pointText: "新芯片算力提升 40%。",
            snippet: "今天 芯片 发布会 产品 参数 工艺",
            ageDays: 0
        )
        return RAXSample(
            id: "recency-undated",
            question: "今天 芯片 发布会",
            recency: .day,
            firstHits: [undated.hit(.tavily, rank: 1), fresh.hit(.tavily, rank: 2)],
            followUpQuery: nil,
            followUpHits: [],
            secondHits: [],
            failFirstProvider: false,
            pages: [undated, fresh],
            mode: .compliant
        )
    }()

    /// `swift.org` and `www.swift.org` serve the same document at the same
    /// path. The automatic side window must not spend a second candidate/read
    /// on the alias, while a different path on the same host stays.
    static let wwwAlias: RAXSample = {
        let canonical = RAXPage(
            slug: "documentation/concurrency",
            host: "swift.org",
            title: "Swift Concurrency",
            fact: "Swift concurrency uses structured tasks and actors to make asynchronous code easier to reason about",
            pointText: "Swift concurrency uses structured tasks and actors.",
            snippet: "Swift concurrency documentation structured tasks actors"
        )
        let alias = RAXPage(
            slug: "documentation/concurrency",
            host: "www.swift.org",
            title: "Swift Concurrency",
            fact: "Swift concurrency uses structured tasks and actors to make asynchronous code easier to reason about",
            pointText: "Swift concurrency uses structured tasks and actors.",
            snippet: "Swift concurrency documentation structured tasks actors"
        )
        let otherPath = RAXPage(
            slug: "blog/release",
            host: "www.swift.org",
            title: "Swift Release Notes",
            fact: "Swift release notes list source compatibility changes and new standard library APIs",
            pointText: "Swift release notes list source compatibility changes.",
            snippet: "Swift release notes source compatibility standard library"
        )
        let independent = RAXPage(
            slug: "swift-concurrency-guide",
            host: "docs.example.org",
            title: "Swift Concurrency Guide",
            fact: "Independent Swift concurrency guide explains task groups and actor isolation with examples",
            pointText: "Independent guide explains task groups and actor isolation.",
            snippet: "Swift concurrency guide task groups actor isolation"
        )
        return RAXSample(
            id: "www-alias",
            question: "Swift concurrency 官方文档 更新",
            recency: .month,
            firstHits: [
                canonical.hit(.tavily, rank: 1),
                alias.hit(.tavily, rank: 2),
            ],
            followUpQuery: nil,
            followUpHits: [],
            secondHits: [
                otherPath.hit(.firecrawl, rank: 1),
                independent.hit(.firecrawl, rank: 2),
            ],
            failFirstProvider: false,
            pages: [canonical, alias, otherPath, independent],
            mode: .compliant
        )
    }()

    static var all: [RAXSample] {
        [comparison, recency, ambiguity, corroboration, noOriginalText, wrongCitation, partialFailure]
    }
}

// MARK: - Metrics

private func raxWindowDays(_ sample: RAXSample) -> Int? {
    sample.strictWindow ? sample.recency.days : nil
}

private struct RAXMetrics {
    var candidateCount = 0
    var candidateDomains = 0
    var readCount = 0
    var readDomains = 0
    var relevantDomains = 0
    var relevantFacts: [String] = []
    var quotes: [String] = []
}

private func raxMetrics(
    sample: RAXSample,
    hits: [SearchHit],
    points: [ReaderAutoSearchSummary.Point],
    readPages: Int,
    windowDays: Int? = nil
) -> RAXMetrics {
    var metrics = RAXMetrics()
    metrics.candidateCount = hits.count
    metrics.candidateDomains = Set(hits.map(\.domain)).count
    metrics.readCount = readPages
    metrics.readDomains = Set(
        points.compactMap { point in
            sample.page(forFact: point.quotes.first ?? "")?.host
        }
    ).count

    let cutoff = windowDays.map { RAXTime.daysAgo($0) }
    func inWindow(_ published: Date?) -> Bool {
        guard let cutoff else { return true }
        guard let published else { return false }
        return published >= cutoff
    }

    let onTopicHits = hits.filter {
        TopicFingerprint.isOnTopic($0.title + " " + $0.snippet, topic: sample.question)
            && inWindow($0.publishedAt)
    }
    metrics.relevantDomains = Set(onTopicHits.map(\.domain)).count

    for point in points {
        for quote in point.quotes {
            guard let page = sample.page(forFact: quote), page.onTopic, inWindow(page.publishedAt) else { continue }
            if !metrics.relevantFacts.contains(quote) {
                metrics.relevantFacts.append(quote)
            }
            metrics.quotes.append("\(page.host): \(quote)")
        }
    }
    return metrics
}

// MARK: - Harness

/// Preset model: builds its JSON from the exact evidence blocks it received.
/// This is a deterministic fixture, not an inference run.
private func raxPresetJSON(
    sample: RAXSample,
    prompt: String,
    call: Int
) -> String {
    let pattern = try! NSRegularExpression(
        pattern: "<evidence_source index=\"(\\d+)\" title=\"([^\"]*)\" host=\"([^\"]*)\""
    )
    let range = NSRange(prompt.startIndex..., in: prompt)
    var blocks: [(index: Int, title: String)] = []
    for match in pattern.matches(in: prompt, range: range) {
        guard let indexRange = Range(match.range(at: 1), in: prompt),
              let titleRange = Range(match.range(at: 2), in: prompt),
              let index = Int(prompt[indexRange]) else { continue }
        blocks.append((index, String(prompt[titleRange])))
    }

    var pointObjects: [[String: Any]] = []
    switch sample.mode {
    case .compliant:
        for block in blocks.prefix(3) {
            guard let page = sample.page(titled: block.title) else { continue }
            pointObjects.append([
                "text": page.pointText,
                "evidence": [["index": block.index, "quote": page.fact]],
            ])
        }
    case .absentQuote:
        pointObjects = [[
            "text": "该产品将提前三个月上市。",
            "evidence": [[
                "index": blocks.first?.index ?? 1,
                "quote": "据内部人士独家透露，该产品将提前三个月上市，售价上调百分之三十",
            ]],
        ]]
    case .wrongCitation:
        guard let first = blocks.first,
              let firstPage = sample.page(titled: first.title),
              blocks.count >= 2 else { break }
        pointObjects = [
            [
                "text": firstPage.pointText,
                "evidence": [["index": first.index, "quote": firstPage.fact]],
            ],
            [
                "text": "该结论得到另一份统计的印证。",
                "evidence": [[
                    "index": blocks[1].index,
                    "quote": firstPage.fact,
                ]],
            ],
        ]
    }

    let object: [String: Any] = ["points": pointObjects, "conflicts": []]
    let data = try! JSONSerialization.data(withJSONObject: object, options: [.sortedKeys])
    return String(decoding: data, as: UTF8.self)
}

private struct RAXBaseline {
    var hits: [SearchHit]
    var points: [ReaderAutoSearchSummary.Point]
    var readCount: Int
    var metrics: RAXMetrics
    var error: String?
}

private final class RAXHarness: @unchecked Sendable {
    let sample: RAXSample
    let readLog = RAXLocked<[String]>([])
    let modelLog = RAXLocked<[Int]>([])
    let queries = RAXLocked<[RAXQueryRecord]>([])

    init(sample: RAXSample) {
        self.sample = sample
    }

    private func makeProvider(_ id: SearchProviderID) -> RAXProvider {
        let sample = self.sample
        switch id {
        case .tavily:
            return RAXProvider(id: id, log: queries) { query in
                if sample.failFirstProvider {
                    throw SearchProviderError.timeout
                }
                if let followUp = sample.followUpQuery, query.text == followUp {
                    return sample.followUpHits
                }
                return sample.firstHits
            }
        default:
            return RAXProvider(id: id, log: queries) { _ in
                sample.secondHits
            }
        }
    }

    private func makeRouter(name: String) -> SearchRouter {
        SearchRouter(
            providers: [makeProvider(.tavily), makeProvider(.firecrawl)],
            cache: ResearchCacheStore(
                directoryURL: TestIsolation.directory("RAXFixedSample/\(sample.id)/\(name)")
            ),
            now: { RAXTime.now }
        )
    }

    private func fixedRead(_ hit: SearchHit) async throws -> PageReadOutcome {
        readLog.with { $0.append(hit.url) }
        guard let page = sample.page(url: hit.url) else {
            return .failed(.unknown)
        }
        return .document(
            ResearchDocument(
                url: hit.url,
                title: page.title,
                text: page.text,
                publishedAt: page.publishedAt,
                fetchedAt: RAXTime.now,
                source: .direct
            )
        )
    }

    func makeService(localResults: [ReaderAutoSearchLocalResult] = []) -> ReaderAutoSearchService {
        let router = makeRouter(name: "service-\(UUID().uuidString)")
        let sample = self.sample
        return ReaderAutoSearchService(
            dependencies: ReaderAutoSearchDependencies(
                authorize: { .granted(epoch: 1) },
                networkAvailable: { true },
                localSearch: { _ in localResults },
                search: { query, configuration, ticket in
                    try await router.search(
                        query,
                        configuration: configuration,
                        maxAttempts: 2,
                        maxProviderAttempts: 1,
                        useCache: true,
                        maxAge: SearchHitCache.aiSearchMaxAge,
                        ticket: ticket
                    )
                },
                read: { try await self.fixedRead($0) },
                summarize: { request in
                    let call = self.modelLog.with { value -> Int in
                        value.append(1)
                        return value.count
                    }
                    let prompt = request.messages.last(where: { $0.role == .user })?.content ?? ""
                    return AIChatResponse(
                        text: raxPresetJSON(sample: sample, prompt: prompt, call: call),
                        truncated: false
                    )
                },
                canDispatchSummary: { true },
                searchSettings: ReaderAutoSearchSearchSettings(
                    enabledProviders: [.tavily, .firecrawl],
                    automaticDailyLimit: 20
                ),
                language: .zh,
                model: "fixed-sample-preset",
                thinking: .providerDefault,
                now: { RAXTime.now }
            )
        )
    }

    /// Old first-provider path: the real `ManualSearchGateway`, 8-result cap,
    /// provider failover, then the same fixed pages and the same validator.
    func baseline() async -> RAXBaseline {
        let router = makeRouter(name: "baseline-\(UUID().uuidString)")
        let gateway = ManualSearchGateway(router: router)
        do {
            let batch = try await gateway.search(
                text: sample.question,
                language: .zh,
                enabledProviders: [.tavily, .firecrawl],
                keys: [:],
                recency: sample.recency
            )
            let hits = batch.hits
            let read = await ReaderAutoSearchPageReader.read(
                candidates: hits,
                read: { try await self.fixedRead($0) },
                limits: .standard,
                deadline: RAXTime.now.addingTimeInterval(15),
                now: { RAXTime.now },
                isAllowed: { true },
                onDispatch: { _, _ in }
            )
            let assessed = EvidenceAssessor.heuristic(question: sample.question, sources: read.pages)
            let adopted = assessed.sources.filter {
                $0.duplicateOf == nil && $0.assessment?.adoption != .rejected
            }
            let sources = adopted.enumerated().map { offset, source in
                AISearchSource(
                    index: offset + 1,
                    url: source.url,
                    title: source.title,
                    text: source.text,
                    publishedAt: source.publishedAt,
                    fetchedAt: source.fetchedAt,
                    origin: source.origin,
                    provider: source.provider,
                    assessment: source.assessment
                )
            }
            let prompt = ReaderAutoSearchSummaryBuilder.userPrompt(
                question: sample.question,
                intent: ReaderAutoSearchIntentDetector.analyze(
                    query: sample.question,
                    networkAllowed: true,
                    authorization: .granted(epoch: 1)
                ),
                sources: sources,
                language: .zh
            )
            let payload = ReaderAutoSearchSummaryBuilder.parse(
                raxPresetJSON(sample: sample, prompt: prompt, call: 1)
            )
            let validation = payload.map {
                ReaderAutoSearchSummaryBuilder.validate(
                    payload: $0,
                    sources: sources,
                    language: .zh
                )
            }
            let points = validation?.points ?? []
            return RAXBaseline(
                hits: hits,
                points: points,
                readCount: read.pages.count,
                metrics: raxMetrics(
                    sample: sample,
                    hits: hits,
                    points: points,
                    readPages: read.pages.count,
                    windowDays: raxWindowDays(sample)
                ),
                error: nil
            )
        } catch {
            return RAXBaseline(
                hits: [],
                points: [],
                readCount: 0,
                metrics: raxMetrics(sample: sample, hits: [], points: [], readPages: 0, windowDays: raxWindowDays(sample)),
                error: String(describing: error)
            )
        }
    }
}

private func raxCollect(_ stream: AsyncStream<ReaderAutoSearchEvent>) async -> [ReaderAutoSearchEvent] {
    var events: [ReaderAutoSearchEvent] = []
    for await event in stream {
        events.append(event)
    }
    return events
}

private func raxCandidates(in events: [ReaderAutoSearchEvent]) -> [ReaderAutoSearchCandidateBatch] {
    events.compactMap {
        if case .candidates(let batch) = $0 { return batch }
        return nil
    }
}

private func raxPages(in events: [ReaderAutoSearchEvent]) -> [AISearchSource] {
    events.compactMap {
        if case .pages(let pages) = $0 { return pages }
        return nil
    }.last ?? []
}

private func raxSummaries(in events: [ReaderAutoSearchEvent]) -> [ReaderAutoSearchSummary] {
    events.compactMap {
        if case .summary(let summary) = $0 { return summary }
        return nil
    }
}

private func raxEnd(_ events: [ReaderAutoSearchEvent]) -> ReaderAutoSearchEnd? {
    guard let last = events.last, case .ended(let end) = last else { return nil }
    return end
}

private func raxCompleted(_ events: [ReaderAutoSearchEvent]) -> ReaderAutoSearchCompletion? {
    guard let end = raxEnd(events), case .completed(let completion) = end else { return nil }
    return completion
}

private func raxLogRow(
    _ id: String,
    baseline: RAXMetrics,
    current: RAXMetrics,
    extra: String
) {
    let delta = current.relevantFacts.count - baseline.relevantFacts.count
    print(
        "RA-FIXED \(id) | old8-first-provider domains=\(baseline.relevantDomains) "
            + "facts=\(baseline.relevantFacts.count) read=\(baseline.readCount) | "
            + "bounded domains=\(current.relevantDomains) facts=\(current.relevantFacts.count) "
            + "read=\(current.readCount) | deltaFacts=\(delta) | \(extra)"
    )
    for quote in current.quotes {
        print("RA-FIXED-EVIDENCE \(id) | \(quote)")
    }
}

// MARK: - Service matrix (7 web samples)

final class ReaderAutoSearchFixedSampleMatrixTests: XCTestCase {
    func testFixedSamplesBaselineVersusBoundedExpansion() async {
        for sample in RAXSamples.all {
            let baselineHarness = RAXHarness(sample: sample)
            let baseline = await baselineHarness.baseline()
            let harness = RAXHarness(sample: sample)
            let events = await raxCollect(harness.makeService().run(query: sample.question))
            let summary = raxSummaries(in: events).last
            let pages = raxPages(in: events)
            let points = summary?.points ?? []
            let metrics = raxMetrics(
                sample: sample,
                hits: raxCandidates(in: events).last?.candidates.map(\.hit) ?? [],
                points: points,
                readPages: pages.count,
                windowDays: raxWindowDays(sample)
            )
            let queryTexts = harness.queries.current.map(\.text)
            let allQueries = harness.queries.current
            let diagnostics: ReaderAutoSearchDiagnostics = raxCompleted(events)?.diagnostics
                ?? ReaderAutoSearchDiagnostics()

            raxLogRow(
                sample.id,
                baseline: baseline.metrics,
                current: metrics,
                extra: "providerCalls=\(queryTexts.count) dispatch=\(diagnostics.searchDispatches) "
                    + "summaryDispatches=\(diagnostics.summaryDispatches) "
                    + "notes=\(diagnostics.notes.map(\.rawValue))"
            )

            XCTAssertNil(baseline.error, "\(sample.id): baseline must run: \(baseline.error ?? "")")
            XCTAssertEqual(queryTexts.first, sample.question, "\(sample.id): original wording must stay first")

            switch sample.id {
            case "comparison":
                XCTAssertEqual(Set(allQueries.map(\.recency)), [.month])
                XCTAssertTrue(queryTexts.contains("Galaxy S24"), "missing-side query must run")
                XCTAssertGreaterThan(metrics.relevantDomains, baseline.metrics.relevantDomains)
                XCTAssertGreaterThan(metrics.relevantFacts.count, baseline.metrics.relevantFacts.count)
                XCTAssertTrue(metrics.quotes.contains { $0.contains("galaxy.example") })
                XCTAssertEqual(summary?.points.count, 3)
                let summaryHosts = summary?.sources.map { $0.host }.sorted() ?? []
                XCTAssertEqual(
                    summaryHosts,
                    ["galaxy.example", "news.alpha.example", "tech.beta.example"]
                )

            case "recency":
                XCTAssertEqual(Set(allQueries.map(\.recency)), [.day], "day window must not widen")
                let fresh = raxCandidates(in: events).last?.candidates.filter {
                    ($0.hit.publishedAt ?? .distantPast) >= RAXTime.daysAgo(1)
                } ?? []
                XCTAssertFalse(fresh.isEmpty, "fresh source must enter the new list")
                XCTAssertTrue(
                    baseline.hits.allSatisfy { ($0.publishedAt ?? .distantPast) < RAXTime.daysAgo(1) },
                    "old first-provider list contains only stale hits"
                )
                let cutoff = RAXTime.daysAgo(1)
                let summarySources = summary?.sources ?? []
                XCTAssertEqual(summarySources.count, 2)
                XCTAssertTrue(
                    summarySources.allSatisfy { ($0.publishedAt ?? .distantPast) >= cutoff },
                    "strict-window summary evidence must be published inside the window"
                )
                XCTAssertFalse(
                    summary?.points.contains { point in
                        point.quotes.contains { quote in
                            (sample.page(forFact: quote)?.ageDays ?? 99) > 0
                        }
                    } ?? false,
                    "a stale page must not support a today conclusion"
                )
                XCTAssertGreaterThan(metrics.relevantFacts.count, baseline.metrics.relevantFacts.count)
                XCTAssertTrue(
                    metrics.relevantFacts.contains { sample.page(forFact: $0)?.ageDays == 0 },
                    "a same-day fact must be verified in the new run"
                )
                XCTAssertFalse(
                    baseline.metrics.relevantFacts.contains {
                        sample.page(forFact: $0)?.ageDays == 0
                    },
                    "the old first-provider list had no same-day fact"
                )

            case "ambiguity":
                XCTAssertEqual(baseline.hits.count, 8, "old path keeps its 8-result cap")
                let readTitles = pages.map(\.title)
                XCTAssertFalse(readTitles.isEmpty)
                XCTAssertFalse(
                    readTitles.contains { $0.contains("手机壳") || $0.contains("种植园") },
                    "new ranking must read on-topic pages before off-topic ones"
                )
                XCTAssertTrue(
                    baseline.points.contains { point in
                        point.quotes.contains { sample.page(forFact: $0)?.onTopic == false }
                    },
                    "old ordering spent reads on off-topic pages"
                )
                XCTAssertGreaterThan(metrics.relevantFacts.count, baseline.metrics.relevantFacts.count)

            case "corroboration":
                XCTAssertEqual(baseline.metrics.relevantDomains, 1)
                XCTAssertGreaterThanOrEqual(metrics.relevantDomains, 2)
                XCTAssertGreaterThan(metrics.relevantFacts.count, baseline.metrics.relevantFacts.count)
                XCTAssertTrue(
                    metrics.relevantFacts.contains { quote in
                        sample.page(forFact: quote)?.host == "research.beta.example"
                    },
                    "independent second source must contribute a verified fact"
                )

            case "no-original-text":
                XCTAssertTrue(baseline.points.isEmpty)
                XCTAssertNil(summary, "a quote with no original text must not produce a summary")
                XCTAssertEqual(diagnostics.summaryDispatches, 2, "one repair attempt is allowed")
                XCTAssertTrue(diagnostics.notes.contains(.quotesRejected))
                XCTAssertTrue(diagnostics.notes.contains(.insufficientEvidence))
                XCTAssertFalse(pages.isEmpty, "candidates and pages already read stay valid")
                XCTAssertFalse(
                    (raxCandidates(in: events).last?.candidates.isEmpty ?? true),
                    "web candidates stay visible"
                )

            case "wrong-citation":
                XCTAssertEqual(summary?.points.count, 1, "only the verified point survives")
                let evidence = summary?.points.first?.evidence ?? []
                XCTAssertEqual(evidence, [1])
                XCTAssertTrue(diagnostics.notes.contains(.quotesRejected))
                XCTAssertEqual(diagnostics.summaryDispatches, 1)
                XCTAssertFalse(
                    summary?.points.contains { $0.evidence.contains(2) } ?? false,
                    "the wrong citation must not be adopted"
                )

            case "partial-failure":
                guard let completion = raxCompleted(events) else {
                    return XCTFail("partial failure must still complete")
                }
                XCTAssertTrue(completion.producedSummary)
                XCTAssertFalse(completion.diagnostics.notes.contains(.searchUnavailable))
                XCTAssertTrue(completion.diagnostics.notes.contains(.partialProviders))
                XCTAssertTrue(
                    raxCandidates(in: events).last?.failures.contains {
                        $0.provider == .tavily && $0.reason == .timeout
                    } ?? false,
                    "the failed provider must be reported, not hidden"
                )
                XCTAssertFalse(raxCandidates(in: events).last?.candidates.isEmpty ?? true)
                XCTAssertLessThanOrEqual(completion.diagnostics.searchDispatches, 6)
                XCTAssertEqual(completion.diagnostics.readDispatches, 3)
                XCTAssertEqual(completion.diagnostics.pageCount, 2)
                XCTAssertEqual(summary?.points.count, 2)

            default:
                XCTFail("unhandled fixed sample \(sample.id)")
            }
        }
    }

    func testStrictWindowExcludesUndatedPageFromSummaryEvidence() async {
        let sample = RAXSamples.recencyUndated
        let harness = RAXHarness(sample: sample)
        let events = await raxCollect(harness.makeService().run(query: sample.question))
        let summary = raxSummaries(in: events).last
        let pages = raxPages(in: events)

        XCTAssertEqual(summary?.sources.count, 1)
        XCTAssertTrue(
            summary?.sources.allSatisfy { $0.publishedAt != nil } ?? false,
            "an undated page must not support a strict-window conclusion"
        )
        guard let undated = sample.pages.first(where: \.undated) else {
            return XCTFail("fixture must contain an undated page")
        }
        XCTAssertFalse(
            summary?.points.contains { $0.quotes.contains(undated.fact) } ?? false,
            "the undated fact must not be adopted"
        )
        XCTAssertTrue(
            pages.contains { $0.publishedAt == nil },
            "the undated page may stay in the page event, but not in summary evidence"
        )
        let keptUndated = pages.first { $0.publishedAt == nil }
        XCTAssertEqual(
            keptUndated?.assessment?.reason,
            .heuristic,
            "a kept undated page stays explicitly unverified (readability only)"
        )
        XCTAssertEqual(summary?.basis, .externalLimited)
        print(
            "RA-FIXED recency-undated | summarySources=\(summary?.sources.count ?? 0) "
                + "pageEventUndated=\(pages.filter { $0.publishedAt == nil }.count) "
                + "notes=\(raxCompleted(events)?.diagnostics.notes.map(\.rawValue) ?? [])"
        )
    }

    func testWWWAliasIsDeduplicatedOnlyInAutomaticPath() async {
        let sample = RAXSamples.wwwAlias
        let canonical = sample.pages[0]
        let alias = sample.pages[1]
        XCTAssertNotEqual(
            ContentIdentity.canonicalURL(canonical.url),
            ContentIdentity.canonicalURL(alias.url),
            "global identity must keep www and non-www apart"
        )

        let baseline = await RAXHarness(sample: sample).baseline()
        XCTAssertEqual(baseline.hits.count, 2, "manual path keeps both host spellings")

        let harness = RAXHarness(sample: sample)
        let events = await raxCollect(harness.makeService().run(query: sample.question))
        let candidates = raxCandidates(in: events).last?.candidates.map(\.hit) ?? []
        let pages = raxPages(in: events)
        let summary = raxSummaries(in: events).last

        XCTAssertEqual(candidates.count, 3, "the automatic path spends one slot per document")
        XCTAssertEqual(
            candidates.filter { $0.title == "Swift Concurrency" }.count,
            1,
            "www and non-www spellings of the same path are one candidate"
        )
        XCTAssertTrue(candidates.contains { $0.url == "https://swift.org/documentation/concurrency" })
        XCTAssertTrue(
            candidates.contains { $0.url == "https://www.swift.org/blog/release" },
            "a different path on the same host stays independent"
        )
        XCTAssertEqual(pages.filter { $0.title == "Swift Concurrency" }.count, 1)
        XCTAssertEqual(summary?.sources.count, 3)
        print(
            "RA-FIXED www-alias | manualCandidates=\(baseline.hits.count) "
                + "autoCandidates=\(candidates.count) summarySources=\(summary?.sources.count ?? 0) "
                + "manualError=\(baseline.error ?? "none")"
        )
    }
}

// MARK: - End-to-end through the real session model

@MainActor
final class ReaderAutoSearchFixedSampleSessionTests: XCTestCase {
    private func waitForSession(
        _ session: ReaderAutoSearchSessionModel,
        timeout: TimeInterval = 8
    ) async -> Bool {
        let limit = Date().addingTimeInterval(timeout)
        while Date() < limit {
            if session.phase != .running, session.phase != .idle {
                return true
            }
            try? await Task.sleep(nanoseconds: 5_000_000)
        }
        return false
    }

    func testComparisonSampleRunsFromSubmitToValidatedSummary() async {
        let sample = RAXSamples.comparison
        let harness = RAXHarness(sample: sample)
        let settings = AppSettings()
        settings.readerAutoSearchConsent = .granted

        let session = ReaderAutoSearchSessionModel(networkSource: ReaderAutoSearchInMemoryNetworkSource())
        session.makeService = { _, _, local in harness.makeService(localResults: local) }
        session.submit(query: sample.question, settings: settings, isPrivate: false, localResults: [])

        let finished = await waitForSession(session)
        XCTAssertTrue(finished, "session must leave .running")

        XCTAssertEqual(session.phase, .completed)
        XCTAssertTrue(session.requestedExternal)
        XCTAssertTrue(session.showsResults(for: sample.question))
        XCTAssertFalse(session.candidates.isEmpty)
        XCTAssertTrue(session.candidatesAreFinal)
        XCTAssertEqual(session.pages.count, 3)
        XCTAssertEqual(session.summary?.points.count, 3)

        guard let summary = session.summary else {
            return XCTFail("summary must be produced from the fixed pages")
        }
        let quotes = summary.points.flatMap(\.quotes)
        XCTAssertEqual(quotes.count, 3)
        for quote in quotes {
            XCTAssertNotNil(
                sample.page(forFact: quote),
                "every quote must exist verbatim in a fixed page"
            )
        }
        XCTAssertTrue(
            summary.sources.contains { $0.host == "galaxy.example" },
            "the missing comparison side must be read in this run"
        )
        XCTAssertEqual(summary.basis, .externalLimited)
        XCTAssertFalse(summary.isArchived)
        XCTAssertEqual(summary.model, "fixed-sample-preset", "model name is the fixture, not real inference")

        let baseline = await RAXHarness(sample: sample).baseline()
        let metrics = raxMetrics(
            sample: sample,
            hits: session.candidates.map(\.hit),
            points: summary.points,
            readPages: session.pages.count,
            windowDays: raxWindowDays(sample)
        )
        raxLogRow(
            "session-\(sample.id)",
            baseline: baseline.metrics,
            current: metrics,
            extra: "phase=\(session.phase) candidates=\(session.candidates.count) "
                + "revision=\(session.revision)"
        )
        XCTAssertGreaterThan(metrics.relevantFacts.count, baseline.metrics.relevantFacts.count)
    }

    func testPrivateQueryNeverDispatchesThroughTheSessionModel() async {
        let sample = RAXSamples.comparison
        let harness = RAXHarness(sample: sample)
        let settings = AppSettings()
        settings.readerAutoSearchConsent = .granted

        let session = ReaderAutoSearchSessionModel(networkSource: ReaderAutoSearchInMemoryNetworkSource())
        session.makeService = { _, _, local in harness.makeService(localResults: local) }
        session.submit(
            query: RAXSamples.privateQuery,
            settings: settings,
            isPrivate: false,
            localResults: []
        )

        let finished = await waitForSession(session)
        XCTAssertTrue(finished)
        XCTAssertEqual(session.phase, .localOnly)
        XCTAssertEqual(session.localOnlyReason, .privateContent)
        XCTAssertTrue(session.candidates.isEmpty)
        XCTAssertTrue(session.pages.isEmpty)
        XCTAssertNil(session.summary)
        XCTAssertEqual(harness.queries.current.count, 0, "no provider may be contacted")
        XCTAssertEqual(harness.readLog.current.count, 0, "no page may be fetched")
        XCTAssertEqual(harness.modelLog.current.count, 0, "no model may be called")
    }

    func testPrivateQueryServiceEndsLocalOnlyWithoutDispatch() async {
        let harness = RAXHarness(sample: RAXSamples.comparison)
        let events = await raxCollect(harness.makeService().run(query: RAXSamples.privateQuery))

        guard let end = raxEnd(events), case .localOnly(.privateContent) = end else {
            return XCTFail("private content must end local-only")
        }
        XCTAssertEqual(harness.queries.current.count, 0)
        XCTAssertEqual(harness.readLog.current.count, 0)
        XCTAssertEqual(harness.modelLog.current.count, 0)
        XCTAssertTrue(raxCandidates(in: events).isEmpty)
        XCTAssertTrue(raxSummaries(in: events).isEmpty)
    }
}
