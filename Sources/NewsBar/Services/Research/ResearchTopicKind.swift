import Foundation

/// What kind of subject a research topic is about, used only to decide which
/// of the five reader questions are worth asking.
///
/// This exists because the five angles are not equally applicable to every
/// topic. Measured on a real run: the gap round asked "金正恩抵达北京 其他市场
/// 同行 对比" and "金正恩抵达北京 排名 份额 占比" — commercial questions about a
/// diplomatic trip. Both searches returned unrelated pages, cost two requests,
/// and contributed no evidence. The angle vocabulary is still five, but a
/// political or entertainment subject has no market share to rank.
///
/// The classification is deliberately small and keyword-based. It runs on the
/// topic title only, never on page bodies, so it cannot be talked into a
/// different class by untrusted content. A topic that matches nothing stays
/// `.general`, which keeps every angle available — the conservative default.
enum ResearchTopicKind: String, Sendable, Equatable, CaseIterable {
    case political
    case business
    case tech
    case entertainment
    case general

    /// Order matters: the first match wins. Politics outranks commerce because
    /// "关税" and "制裁" appear in both registers, and the diplomatic reading is
    /// the one whose commercial angles misfire.
    static func classify(_ title: String) -> ResearchTopicKind {
        let text = title.lowercased()
        if contains(text, any: politicalTerms) { return .political }
        if contains(text, any: entertainmentTerms) { return .entertainment }
        if contains(text, any: businessTerms) { return .business }
        if contains(text, any: techTerms) { return .tech }
        return .general
    }

    /// Whether a gap query for this angle can plausibly return material for
    /// this kind of subject.
    ///
    /// `compare` and `structure` are market questions. For a political or
    /// entertainment subject they ask for rankings and market share that do not
    /// exist, and search returns either nothing or unrelated listicles.
    func supports(_ angle: ResearchAngle) -> Bool {
        switch self {
        case .political, .entertainment:
            switch angle {
            case .compare, .structure: return false
            case .time, .cause, .next: return true
            }
        case .business, .tech, .general:
            return true
        }
    }

    private static func contains(_ text: String, any needles: [String]) -> Bool {
        needles.contains { text.contains($0) }
    }

    private static let politicalTerms: [String] = [
        "总统", "主席", "总理", "首相", "议会", "国会", "政府", "国务院", "外交部",
        "外交", "访华", "抵达", "会见", "会谈", "选举", "大选", "制裁", "关税",
        "国防", "军队", "战争", "停火", "和平", "条约", "大使", "部长", "白宫",
        "克里姆林宫", "欧盟", "联合国", "北约", "总书记", "政治局", "人大", "政协",
        "特朗普", "普京", "习近平", "金正恩", "泽连斯基", "拜登", "马克龙",
        "president", "prime minister", "parliament", "congress", "senate",
        "election", "sanction", "tariff", "diplomat", "summit", "treaty",
        "kremlin", "white house", "nato", "united nations",
    ]

    private static let entertainmentTerms: [String] = [
        "明星", "歌手", "演员", "导演", "演唱会", "阵容", "综艺", "电影", "电视剧",
        "剧集", "大赏", "颁奖", "票房", "专辑", "单曲", "粉丝", "偶像", "球员",
        "球队", "比赛", "夺冠", "奥运", "世界杯", "联赛", "转会", "综艺节目",
        "celebrity", "singer", "actor", "concert", "album", "box office",
        "tournament", "match", "league", "olympics", "world cup",
    ]

    private static let businessTerms: [String] = [
        "销量", "营收", "股价", "财报", "回购", "资本", "融资", "上市", "ipo",
        "并购", "收购", "利率", "汇率", "市值", "利润", "亏损", "投资", "基金",
        "债券", "银行", "保险", "房地产", "出口", "进口", "贸易", "增长", "同比",
        "revenue", "earnings", "stock", "market share", "ipo", "acquisition",
        "merger", "interest rate", "inflation", "gdp", "trade", "export",
    ]

    private static let techTerms: [String] = [
        "芯片", "模型", "人工智能", "手机", "发布", "系统", "硬件", "软件", "算法",
        "算力", "半导体", "大模型", "处理器", "显卡", "操作系统", "应用", "平台",
        "ai", "chip", "semiconductor", "smartphone", "model", "algorithm",
        "software", "hardware", "operating system", "gpu", "cpu",
    ]
}
