import Foundation

/// Deterministic intent rules for the automatic side-window search.
///
/// The detector answers three questions before a single request is sent:
/// may anything leave the device, which time window must every query use, and
/// what kind of answer is this. It deliberately has no model dependency: the
/// privacy decision cannot be delegated to a remote call.
enum ReaderAutoSearchIntentDetector {
    static let maxQueryCharacters = 200
    private static let maxModels = 3

    // MARK: - Entry

    static func analyze(
        query: String,
        networkAllowed: Bool,
        authorization: ReaderAutoSearchAuthorization
    ) -> ReaderAutoSearchIntent {
        let sanitized = SecurityPolicies.sanitizeUserInput(query)
        let capped = String(sanitized.prefix(maxQueryCharacters))
            .trimmingCharacters(in: .whitespacesAndNewlines)

        let models = productModels(in: capped)
        let sideSplit = comparisonSides(in: capped, models: models)
        let isComparison = sideSplit.sides.count >= 2 || containsComparisonWord(capped)
        let recency = effectiveRecency(for: capped)
        let kind = answerKind(for: capped, isComparison: isComparison)

        let base = ReaderAutoSearchIntent(
            query: capped,
            route: .web,
            localOnlyReason: nil,
            recency: recency.value,
            isEncyclopedic: recency.isEncyclopedic,
            hasStrictTimeWindow: recency.hasStrictWindow,
            isComparison: isComparison,
            models: models,
            comparisonSides: sideSplit.sides,
            kind: kind
        )

        guard !capped.isEmpty else {
            return base.with(route: .localOnly, reason: .emptyQuery)
        }
        // Private material is never sent to a search provider, even when the
        // user is otherwise authorized. This is a content rule, not consent.
        if looksPrivate(capped) {
            return base.with(route: .localOnly, reason: .privateContent)
        }
        if !networkAllowed {
            return base.with(route: .localOnly, reason: .offline)
        }
        guard authorization.isGranted else {
            return base.with(route: .localOnly, reason: .notAuthorized)
        }
        if looksObviouslyLocal(capped) {
            return base.with(route: .localOnly, reason: .obviouslyLocal)
        }
        return base
    }

    /// The single live restriction shared by input preview and submit. It
    /// never grants authorization and never fabricates `.granted`: an empty
    /// input, private content, an obviously local request or offline state
    /// stops before any consent prompt or dispatch.
    static func liveRestriction(
        query: String,
        isPrivate: Bool,
        isOnline: Bool
    ) -> ReaderAutoSearchLocalOnlyReason? {
        let sanitized = SecurityPolicies.sanitizeUserInput(query)
        let capped = String(sanitized.prefix(maxQueryCharacters))
            .trimmingCharacters(in: .whitespacesAndNewlines)
        if capped.isEmpty { return .emptyQuery }
        if isPrivate || looksPrivate(capped) { return .privateContent }
        if looksObviouslyLocal(capped) { return .obviouslyLocal }
        if !isOnline { return .offline }
        return nil
    }

    // MARK: - Recency

    /// The run's one window. A named relative window always wins; an
    /// encyclopedia/definition question and an absolute year are never forced
    /// into the default month. Nothing here widens a narrower window.
    static func effectiveRecency(for query: String) -> (
        value: SearchRecency,
        isEncyclopedic: Bool,
        hasStrictWindow: Bool
    ) {
        let planner = QueryPlanner.recency(for: query)
        switch planner {
        case .day, .week, .quarter, .year:
            return (planner, false, true)
        case .all:
            return (.all, isEncyclopedic(query), false)
        case .month:
            if isEncyclopedic(query) || hasAbsoluteDate(query) {
                return (.all, isEncyclopedic(query), false)
            }
            return (.month, false, false)
        }
    }

    static func isEncyclopedic(_ query: String) -> Bool {
        let text = query.lowercased()
        if contains(text, any: [
            "百科", "维基", "词条", "定义",
            "wikipedia", "wiki", "encyclopedia", "definition",
        ]) {
            return true
        }
        // `QueryPlanner` returns `.all` only for its conceptual-question branch.
        return QueryPlanner.recency(for: query) == .all
    }

    static func hasAbsoluteDate(_ query: String) -> Bool {
        for regex in absoluteDatePatterns where regex.firstMatch(
            in: query,
            range: NSRange(query.startIndex..., in: query)
        ) != nil {
            return true
        }
        return false
    }

    // MARK: - Product models

    /// Conservative extraction: a token needs at least one letter and one
    /// digit. Bare years, prices, measured quantities and plain numbers are not
    /// models.
    ///
    /// The old implementation used two regular expressions whose repeated
    /// groups could backtrack (`[A-Za-z0-9]*` followed by
    /// `(?:[ _-]?\d+[A-Za-z]*)+`, and `[\p{Han}]{2,}` followed by
    /// `(?:[ ]?\d+[A-Za-z]*)+`). A reader query is untrusted, so a long digit
    /// run could make matching expensive, and a Chinese phrase followed by a
    /// number became a "model" ("销量同比增长 10"). This scanner is linear,
    /// bounded to `maxQueryCharacters`, and treats a measured quantity as a
    /// quantity.
    static func productModels(
        in query: String,
        limit: Int = ReaderAutoSearchIntentDetector.maxQueryCharacters
    ) -> [String] {
        let capped = String(query.prefix(max(0, limit)))
        let text = capped.folding(
            options: [.widthInsensitive],
            locale: Locale(identifier: "en_US_POSIX")
        )
        let tokens = modelScanTokens(in: text)
        var found: [String] = []
        var seen: Set<String> = []
        var index = 0

        func append(_ raw: String) {
            let trimmed = raw
                .trimmingCharacters(in: .whitespacesAndNewlines)
                .trimmingCharacters(in: CharacterSet(charactersIn: "-_"))
            guard trimmed.count >= 2, trimmed.count <= 40,
                  trimmed.contains(where: { $0.isLetter }),
                  trimmed.contains(where: { $0.isNumber }),
                  !nonModelTokens.contains(trimmed.lowercased()) else { return }
            let key = trimmed.lowercased()
            guard seen.insert(key).inserted else { return }
            found.append(trimmed)
        }

        while index < tokens.count, found.count < maxModels {
            let token = tokens[index]
            index += 1
            if token.kind == .latin, isLatinModelName(token.text) {
                if !hasMeasureAfterNumber(tokens, numberIndex: index - 1) { append(token.text) }
                continue
            }
            guard index < tokens.count else { break }
            switch token.kind {
            case .latin:
                guard token.text.unicodeScalars.allSatisfy(isASCIILetter),
                      !quantityLatinWords.contains(token.text.lowercased()) else { continue }
            case .han:
                guard !isQuantityHanPrefix(token.text) else { continue }
            case .number, .other:
                continue
            }
            let next = tokens[index]
            guard isJoinableGap(next.gap), !hasMeasureAfterNumber(tokens, numberIndex: index) else {
                continue
            }
            switch next.kind {
            case .number:
                guard !next.isDecimal, !isPlausibleYear(next.text) else { continue }
            case .latin:
                guard isLatinModelName(next.text), !nonModelTokens.contains(next.text.lowercased()) else {
                    continue
                }
            default:
                continue
            }
            append(token.text + separator(for: next.gap) + next.text)
            index += 1
        }
        return found
    }

    private struct ModelScanToken {
        enum Kind {
            case latin
            case han
            case number
            case other
        }

        let kind: Kind
        let text: String
        /// Whitespace/punctuation between the previous token and this one.
        let gap: String
        /// A decimal point follows this number run (`10.5`).
        let isDecimal: Bool
    }

    private static func modelScanTokens(in text: String) -> [ModelScanToken] {
        let scalars = Array(text.unicodeScalars)
        var tokens: [ModelScanToken] = []
        var gap = ""
        var index = 0

        func slice(_ range: Range<Int>) -> String {
            var value = ""
            for position in range {
                value.unicodeScalars.append(scalars[position])
            }
            return value
        }

        while index < scalars.count {
            let scalar = scalars[index]
            if isASCIILetter(scalar) {
                let start = index
                index += 1
                while index < scalars.count,
                      isASCIILetter(scalars[index])
                        || isASCIIDigit(scalars[index])
                        || isLatinJoiner(scalars[index]) {
                    index += 1
                }
                while index > start, isLatinJoiner(scalars[index - 1]) {
                    index -= 1
                }
                tokens.append(ModelScanToken(
                    kind: .latin,
                    text: slice(start..<index),
                    gap: gap,
                    isDecimal: false
                ))
                gap = ""
                continue
            }
            if isASCIIDigit(scalar) {
                let start = index
                index += 1
                while index < scalars.count, isASCIIDigit(scalars[index]) {
                    index += 1
                }
                var decimal = false
                if index < scalars.count, scalars[index].value == 46,
                   index + 1 < scalars.count, isASCIIDigit(scalars[index + 1]) {
                    decimal = true
                }
                tokens.append(ModelScanToken(
                    kind: .number,
                    text: slice(start..<index),
                    gap: gap,
                    isDecimal: decimal
                ))
                gap = ""
                continue
            }
            if isHan(scalar) {
                let start = index
                index += 1
                while index < scalars.count, isHan(scalars[index]) {
                    index += 1
                }
                tokens.append(ModelScanToken(
                    kind: .han,
                    text: slice(start..<index),
                    gap: gap,
                    isDecimal: false
                ))
                gap = ""
                continue
            }
            if CharacterSet.whitespacesAndNewlines.contains(scalar)
                || isLatinJoiner(scalar) {
                gap.unicodeScalars.append(scalar)
                index += 1
                continue
            }
            // Percent signs, decimal points and other punctuation are real
            // separators. Without an `.other` token a trailing "%" was never
            // visible to the measurement checks.
            var other = ""
            other.unicodeScalars.append(scalar)
            tokens.append(ModelScanToken(
                kind: .other,
                text: other,
                gap: gap,
                isDecimal: false
            ))
            gap = ""
            index += 1
        }
        return tokens
    }

    private static func isLatinModelName(_ text: String) -> Bool {
        guard let first = text.unicodeScalars.first, isASCIILetter(first) else { return false }
        return isModelName(text)
    }

    private static func isModelName(_ text: String) -> Bool {
        guard text.count >= 2, text.count <= 40 else { return false }
        return text.contains(where: { $0.isLetter })
            && text.contains(where: { $0.isNumber })
    }

    private static func isJoinableGap(_ gap: String) -> Bool {
        let trimmed = gap.trimmingCharacters(in: .whitespacesAndNewlines)
        return trimmed.isEmpty || trimmed == "-" || trimmed == "_"
    }

    private static func separator(for gap: String) -> String {
        let trimmed = gap.trimmingCharacters(in: .whitespacesAndNewlines)
        if trimmed.isEmpty { return gap.isEmpty ? "" : " " }
        return trimmed
    }

    private static func isModelHanPrefix(_ text: String) -> Bool {
        text.count >= 2 && text.count <= 8
    }

    /// A Chinese phrase followed by a number is only a model when the phrase
    /// is a name, not a metric or a change description.
    private static func isQuantityHanPrefix(_ text: String) -> Bool {
        guard isModelHanPrefix(text) else { return true }
        return quantityHanTerms.contains { text.contains($0) }
    }

    /// "苹果 10 月" and "小米 15 元" are quantities, not models. A number
    /// immediately followed by a unit or measure word is not a model suffix.
    private static func hasMeasureAfterNumber(
        _ tokens: [ModelScanToken],
        numberIndex: Int
    ) -> Bool {
        guard numberIndex + 1 < tokens.count else { return false }
        let after = tokens[numberIndex + 1]
        if after.kind == .han {
            return measureHanPrefixes.contains { after.text.hasPrefix($0) }
        }
        return ["%", "％", "percent", "pct", "million", "billion", "units", "usd"]
            .contains(after.text.lowercased())
    }

    /// A bare four-digit number is a year, a date or an ordinal far more often
    /// than a model number. Four-digit models outside 1900–2099 (RTX 5090,
    /// PC 2545) stay models.
    private static func isPlausibleYear(_ text: String) -> Bool {
        guard text.count == 4, let year = Int(text) else { return false }
        return (1900...2099).contains(year)
    }

    private static func isASCIILetter(_ scalar: Unicode.Scalar) -> Bool {
        (65...90).contains(scalar.value) || (97...122).contains(scalar.value)
    }

    private static func isASCIIDigit(_ scalar: Unicode.Scalar) -> Bool {
        (48...57).contains(scalar.value)
    }

    private static func isLatinJoiner(_ scalar: Unicode.Scalar) -> Bool {
        scalar.value == 45 || scalar.value == 95
    }

    private static func isHan(_ scalar: Unicode.Scalar) -> Bool {
        switch scalar.value {
        case 0x3400...0x4DBF, 0x4E00...0x9FFF, 0xF900...0xFAFF:
            return true
        default:
            return false
        }
    }

    // MARK: - Comparison

    static func comparisonSides(
        in query: String,
        models: [String]
    ) -> (isComparison: Bool, sides: [String]) {
        for separator in comparisonSeparators {
            let parts = query
                .components(separatedBy: separator)
                .map { cleanComparisonSide($0.trimmingCharacters(in: .whitespacesAndNewlines)) }
                .filter { !$0.isEmpty }
            guard parts.count == 2 else { continue }
            guard parts.allSatisfy({ $0.count >= 2 && $0.count <= 60 }) else { continue }
            // A phrase comparison must cover at least one real side. "价格
            // 对比 销量" stays a comparison answer, but it must not synthesize a
            // "价格" or "销量" side query. Keeping only real sides also stops a
            // measured quantity from becoming the missing side.
            let realSides = parts.filter { isRealComparisonSide($0, models: models) }
            guard !realSides.isEmpty else { continue }
            return (true, realSides)
        }
        if models.count == 2 {
            return (true, models)
        }
        return (containsComparisonWord(query), [])
    }

    /// A side is real when it names a product/model or real content, not only a
    /// metric, a change verb or a bare quantity. This is deliberately smaller
    /// than the full relevance policy: it only decides whether a phrase split
    /// produced a usable side.
    private static func isRealComparisonSide(_ side: String, models: [String]) -> Bool {
        let lower = side.lowercased()
        if models.contains(where: { model in
            let key = model.lowercased()
            return !key.isEmpty && lower.contains(key)
        }) {
            return true
        }

        for word in latinWords(in: lower) where word.count >= 2 {
            if !comparisonNonSideWords.contains(word) { return true }
        }

        var rest = lower
        for term in comparisonNonSideTerms {
            rest = rest.replacingOccurrences(of: term, with: "")
        }
        return rest.unicodeScalars.contains(where: isHan)
    }

    private static func latinWords(in text: String) -> [String] {
        text.split { character in
            !(character.isLetter || character.isNumber)
        }
        .map(String.init)
        .filter { word in
            word.unicodeScalars.contains(where: isASCIILetter)
        }
    }

    private static let comparisonNonSideWords: Set<String> = [
        "price", "prices", "pricing", "cost", "costs", "sales", "growth",
        "revenue", "share", "shares", "data", "rank", "ranking", "volume",
        "units", "inventory", "market", "index", "percent", "statistics",
        "trend", "outlook", "report", "analysis",
    ]

    private static let comparisonNonSideTerms: [String] = [
        "价格", "售价", "销量", "增长", "上涨", "下降", "同比", "环比", "数据",
        "统计", "份额", "排名", "收入", "利润", "成本", "费用", "市场", "趋势",
        "展望", "分析", "报告", "预测", "表现", "情况", "区别", "差异",
        "对比", "比较",
    ]

    /// "Galaxy S24 哪个好" is a side plus a question tail. The tail must not be
    /// part of the gap query, or the coverage check can never find that side.
    static func cleanComparisonSide(_ raw: String) -> String {
        var text = raw.trimmingCharacters(in: .whitespacesAndNewlines)
        let tails = [
            "哪个更好", "哪个好", "哪个更值得买", "怎么选", "如何选择",
            "有什么区别", "的区别", "更好",
        ]
        var changed = true
        while changed {
            changed = false
            for tail in tails where text.hasSuffix(tail) {
                text = String(text.dropLast(tail.count))
                    .trimmingCharacters(in: .whitespacesAndNewlines)
                changed = true
                break
            }
        }
        return text
    }

    static func containsComparisonWord(_ query: String) -> Bool {
        let text = query.lowercased()
        return contains(text, any: [
            " vs ", "vs.", " versus ", "对比", "比较", "相比", "区别", "哪个好",
            "compare", "comparison", "difference between",
        ])
    }

    // MARK: - Privacy / locality

    /// Conservative privacy gate. A false positive costs one web expansion; a
    /// false negative sends private material to a third party.
    static func looksPrivate(_ query: String) -> Bool {
        let text = query.lowercased()
        if contains(text, any: [
            "密码", "口令", "验证码", "身份证", "护照号", "银行卡", "信用卡",
            "手机号", "电话号码", "家庭住址", "住址", "私钥", "密钥",
            "api key", "apikey", "api secret", "client secret", "private key",
            "access token", "refresh token", "bearer token", "ssh key",
            "password", "passcode", "social security", "credit card", "cvv",
        ]) {
            return true
        }
        for regex in privateNumberPatterns {
            if regex.firstMatch(in: query, range: NSRange(query.startIndex..., in: query)) != nil {
                return true
            }
        }
        return false
    }

    /// Queries that name a local surface, a file, or a URL have nothing to gain
    /// from a web search and must not spend one.
    static func looksObviouslyLocal(_ query: String) -> Bool {
        let text = query.lowercased().trimmingCharacters(in: .whitespacesAndNewlines)
        if text.isEmpty { return true }
        if text.hasPrefix("http://") || text.hasPrefix("https://") || text.hasPrefix("file://") {
            return true
        }
        if text.hasPrefix("www.") { return true }
        if looksLikePath(text) { return true }
        if looksLikeDomain(text) { return true }
        return contains(text, any: [
            "打开设置", "偏好设置", "我的收藏", "收藏夹", "阅读历史", "浏览历史",
            "本地文件", "下载目录", "清空缓存", "清理缓存", "导出数据",
            "本地搜索", "当前页面", "这篇文章", "已读文章", "我的下载",
            "open settings", "my favorites", "my favourites", "reading history",
            "browse history", "local files", "download folder", "clear cache",
            "export data", "this page", "current page", "this article",
        ])
    }

    // MARK: - Answer kind

    static func answerKind(for query: String, isComparison: Bool) -> AnswerKind {
        if isComparison { return .comparison }
        let text = query.lowercased()
        if contains(text, any: [
            "怎么", "如何", "步骤", "教程", "how to", "how do", "steps", "guide",
        ]) {
            return .howto
        }
        if contains(text, any: [
            "多少", "销量", "销售额", "价格", "售价", "份额", "占比", "数据", "统计",
            "排名", "增长", "下降", "同比", "环比",
            "how many", "how much", "price", "sales", "share", "revenue", "growth",
        ]) {
            return .number
        }
        if contains(text, any: [
            "发布", "上市", "发布会", "宣布", "最新", "突发", "新闻", "进展",
            "launch", "announce", "latest", "breaking", "news", "release",
        ]) {
            return .event
        }
        return .term
    }

    // MARK: - Helpers

    private static func looksLikePath(_ text: String) -> Bool {
        if text.hasPrefix("/") || text.hasPrefix("~/") || text.hasPrefix("./") {
            return true
        }
        for suffix in [".pdf", ".md", ".docx", ".xlsx", ".pptx", ".txt", ".csv", ".json"] {
            if text.hasSuffix(suffix) { return true }
        }
        return false
    }

    private static func looksLikeDomain(_ text: String) -> Bool {
        guard !text.contains(" "), let domainOnlyPattern else { return false }
        return domainOnlyPattern.firstMatch(
            in: text,
            range: NSRange(text.startIndex..., in: text)
        ) != nil
    }

    private static func contains(_ text: String, any needles: [String]) -> Bool {
        needles.contains { text.contains($0) }
    }

    private static let comparisonSeparators = [
        " vs ", " vs. ", " versus ", " 对比 ", " 比较 ", "对比", "比较",
    ]

    private static let absoluteDatePatterns: [NSRegularExpression] = [
        try? NSRegularExpression(pattern: "(?<!\\d)(?:19|20)\\d{2}(?!\\d)"),
        try? NSRegularExpression(pattern: "\\d{1,2}\\s*月\\s*\\d{1,2}\\s*日"),
        try? NSRegularExpression(pattern: "(?<!\\d)\\d{4}[-/]\\d{1,2}[-/]\\d{1,2}(?!\\d)"),
    ].compactMap { $0 }

    /// Words that turn a Latin word plus a number into a measured quantity
    /// ("sales 10", "price 15"), not a model.
    private static let quantityLatinWords: Set<String> = [
        "price", "prices", "pricing", "cost", "costs", "fee", "fees",
        "sales", "sale", "growth", "revenue", "revenues", "share", "shares",
        "unit", "units", "volume", "inventory", "rank", "ranking",
        "data", "statistics", "market", "index", "percent", "percentage",
        "rate", "rates", "total", "average", "amount", "number", "count",
        "quarter", "year", "month", "week", "day", "version", "update",
        "up", "down", "rise", "rises", "fall", "falls", "drop", "drops",
        "increase", "decrease", "gain", "gains", "loss", "losses",
        "higher", "lower", "today", "yesterday", "tomorrow",
        "model", "series", "brand", "edition",
        "vs", "versus", "and", "or", "compare", "comparison", "than",
        "by", "from", "to", "in", "on", "at", "with", "for", "the", "a", "an", "of",
    ]

    /// Latin tokens that look like a model (letter + digit) but are a time
    /// reference or fiscal label. "2026 Q3" must not compare Q3 with a phone.
    private static let nonModelTokens: Set<String> = [
        "q1", "q2", "q3", "q4", "h1", "h2",
        "fy23", "fy24", "fy25", "fy26", "fy27",
    ]

    /// Chinese metric/change words that make "销量同比增长 10" a quantity.
    private static let quantityHanTerms: [String] = [
        "价格", "售价", "均价", "报价", "价位", "单价", "总价", "成本", "费用", "支出",
        "销量", "销售量", "出货量", "出货", "产量", "交付量", "交付", "装机量",
        "销售额", "营收", "营业收入", "收入", "利润", "库存", "存货",
        "增长", "上涨", "下跌", "下降", "增加", "减少", "同比", "环比",
        "份额", "占比", "排名", "数据", "统计", "市场", "指数",
        "金额", "总额", "数量", "台数", "涨幅", "跌幅", "百分",
        "季度", "年度", "月份", "日期", "时间",
    ]

    /// A number followed by one of these is a measurement ("10 月", "15 元").
    private static let measureHanPrefixes: [String] = [
        "月", "日", "年", "号", "周", "天", "期", "季", "度", "时", "分", "秒",
        "个", "人", "家", "座", "辆", "台", "部", "只", "次", "倍",
        "元", "块", "万", "亿", "美元", "美金", "人民币", "日元", "欧元", "港元",
        "岁", "米", "公里", "克", "千克", "吨", "升", "度",
    ]

    private static let privateNumberPatterns: [NSRegularExpression] = [
        // Phone/ID-like runs. A 4+4+4+4 card number is matched separately so a
        // product model with four digits is not swept in.
        try? NSRegularExpression(pattern: "(?<!\\d)\\d{11,}(?!\\d)"),
        try? NSRegularExpression(pattern: "(?<!\\d)\\d{4}[ -]?\\d{4}[ -]?\\d{4}[ -]?\\d{4}(?!\\d)"),
    ].compactMap { $0 }

    private static let domainOnlyPattern = try? NSRegularExpression(
        pattern: "^(?:[a-z0-9-]+\\.)+[a-z]{2,}(?:/\\S*)?$"
    )
}

private extension ReaderAutoSearchIntent {
    func with(route: Route, reason: ReaderAutoSearchLocalOnlyReason?) -> ReaderAutoSearchIntent {
        ReaderAutoSearchIntent(
            query: query,
            route: route,
            localOnlyReason: reason,
            recency: recency,
            isEncyclopedic: isEncyclopedic,
            hasStrictTimeWindow: hasStrictTimeWindow,
            isComparison: isComparison,
            models: models,
            comparisonSides: comparisonSides,
            kind: kind
        )
    }
}
