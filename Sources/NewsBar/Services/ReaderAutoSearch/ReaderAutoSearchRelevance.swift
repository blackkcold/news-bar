import Foundation

/// Which relevance contract a web list row is admitted under.
enum QuickSearchWebAdmission: Sendable {
    case manual
    case automatic(ReaderAutoSearchRelevance)
}

/// Shared by automatic metadata admission and page excerpts.
struct ReaderAutoSearchRelevance: Sendable {
    enum Match: Sendable, Equatable {
        case relevant
        case offTopic
        case metricMismatch
    }

    let queryTopic: TopicFingerprint.Prepared
    private let queryAliases: Set<String>
    private struct Side: Sendable {
        let name: String
        let models: Set<String>
        let anchors: Set<String>
    }
    private let comparisonSides: [Side]
    private let queryModels: Set<String>
    private let queryYears: Set<Int>
    private let queryFacets: Facets
    private let queryAnchors: Set<String>
    private let requiredShared: Int
    private let metric: ReaderAutoSearchMetricCheck
    private let statistic: ReaderAutoSearchStatisticCheck
    private let subject: ReaderAutoSearchSubject

    var hasConstrainedSubject: Bool { subject.isConstrained }
    var hasContextualSubject: Bool { subject.isConstrained && !subject.isModelSubject }

    init(query: String) {
        let capped = String(query.prefix(ReaderAutoSearchIntentDetector.maxQueryCharacters))
        let folded = Self.fold(capped)
        let comparison = ReaderAutoSearchSubject.comparisonText(capped, isQuery: true)
        let prepared = TopicFingerprint.prepare(comparison)
        let originalPrepared = TopicFingerprint.prepare(folded)
        let aliases = Self.canonicalAliases(in: comparison, tokens: prepared.tokens)
            .union(Self.specialAliases(in: comparison))
        let models = ReaderAutoSearchIntentDetector.productModels(in: capped)
        let foldedModels = models.map(Self.fold)
        let sides = ReaderAutoSearchIntentDetector.comparisonSides(in: capped, models: models)
        self.queryTopic = prepared
        self.queryAliases = aliases
        self.comparisonSides = sides.sides.map { name in
            let side = ReaderAutoSearchSubject.comparisonText(name, isQuery: false)
            let topic = TopicFingerprint.prepare(side)
            return Side(name: name, models: Self.modelKeys(foldedModels.filter { Self.containsModel($0, in: side) }),
                        anchors: Self.anchors(in: topic.searchTokens)
                            .union(Self.canonicalAliases(in: side, tokens: topic.tokens))
                            .union(Self.specialAliases(in: side)))
        }
        self.queryModels = Self.modelKeys(foldedModels)
        self.queryYears = ReaderAutoSearchFacets.years(in: folded)
        var facets = Self.facets(
            in: folded,
            tokens: originalPrepared.searchTokens,
            intentsText: comparison,
            intentsTokens: prepared.searchTokens
        )
        facets.intents = Self.intents(in: comparison, tokens: prepared.searchTokens)
        self.queryFacets = facets
        self.queryAnchors = Self.anchors(in: prepared.searchTokens).union(aliases)
        self.requiredShared = Self.requiredShared(for: prepared.searchTokens)
        self.metric = ReaderAutoSearchMetricCheck(question: folded)
        self.statistic = ReaderAutoSearchStatisticCheck(question: folded)
        self.subject = ReaderAutoSearchSubject(query: capped)
    }

    /// True only for a page about the query with no measurement disagreement.
    /// The candidate list and the page-text gate use the same answer.
    func matches(_ text: String) -> Bool {
        classify(text) == .relevant
    }

    func classify(_ text: String) -> Match {
        var sides: Set<String> = []
        let capped = String(text.prefix(Self.maxCharacters))
        let folded = Self.fold(capped)
        let matchCopy = ReaderAutoSearchSubject.comparisonText(capped, isQuery: false)
        let prepared = TopicFingerprint.prepare(matchCopy)
        let field = FieldText(
            folded: folded,
            match: matchCopy,
            prepared: prepared,
            aliases: Self.canonicalAliases(in: matchCopy, tokens: prepared.tokens)
                .union(Self.specialAliases(in: matchCopy)),
            intents: Self.intents(in: matchCopy, tokens: prepared.searchTokens),
            models: textModelKeys(in: capped)
        )
        if subject.isConstrained {
            guard subject.pageContainsSubject(in: capped) else { return .offTopic }
        }
        return classify(
            fields: [field],
            subjectSatisfied: subject.isConstrained,
            coveredSides: &sides
        )
    }

    func evaluateCandidate(_ text: String, coveredSides: inout Set<String>) -> (Match, Double) {
        evaluateCandidate(title: text, snippet: "", coveredSides: &coveredSides)
    }

    /// Title and snippet are evaluated as separate fields first, so a brand in
    /// one field can never be glued to a category in the other.
    func evaluateCandidate(
        title: String,
        snippet: String,
        coveredSides: inout Set<String>
    ) -> (Match, Double) {
        let titleInfo = fieldInfo(title)
        let snippetInfo = fieldInfo(snippet)
        let coverage = candidateCoverage(title: titleInfo, snippet: snippetInfo)

        let subjectSatisfied: Bool
        if subject.isConstrained {
            let titleRelation = subject.relation(to: title)
            switch titleRelation {
            case .different, .ambiguous:
                return (.offTopic, coverage)
            case .same:
                subjectSatisfied = true
            case .omitted, .unconstrained:
                let snippetRelation = subject.relation(to: snippet)
                guard snippetRelation == .same else {
                    return (.offTopic, coverage)
                }
                subjectSatisfied = true
            }
        } else {
            subjectSatisfied = false
        }

        let match = classify(
            fields: [titleInfo, snippetInfo],
            subjectSatisfied: subjectSatisfied,
            coveredSides: &coveredSides
        )
        return (match, coverage)
    }

    private struct FieldText: Sendable {
        let folded: String
        let match: String
        let prepared: TopicFingerprint.Prepared
        let aliases: Set<String>
        let intents: Set<String>
        let models: Set<String>
    }

    private func fieldInfo(_ raw: String) -> FieldText {
        let capped = String(raw.prefix(Self.maxCharacters))
        let folded = Self.fold(capped)
        let matchCopy = ReaderAutoSearchSubject.comparisonText(capped, isQuery: false)
        let prepared = TopicFingerprint.prepare(matchCopy)
        return FieldText(
            folded: folded,
            match: matchCopy,
            prepared: prepared,
            aliases: Self.canonicalAliases(in: matchCopy, tokens: prepared.tokens)
                .union(Self.specialAliases(in: matchCopy)),
            intents: Self.intents(in: matchCopy, tokens: prepared.searchTokens),
            models: textModelKeys(in: capped)
        )
    }

    private func textModelKeys(in text: String) -> Set<String> {
        guard !queryModels.isEmpty else { return [] }
        return Self.modelKeys(
            ReaderAutoSearchIntentDetector.productModels(in: text, limit: Self.maxModelCharacters).map(Self.fold)
        )
    }

    private func candidateCoverage(title: FieldText, snippet: FieldText) -> Double {
        let combinedMatch = title.match + " " + snippet.match
        let prepared = TopicFingerprint.prepare(combinedMatch)
        let aliases = title.aliases.union(snippet.aliases)
        let queryTerms = queryTopic.searchTokens
            .union(queryAliases)
            .union(queryModels.map { "model:" + $0 })
        guard !queryTerms.isEmpty else { return 0 }
        let modelTerms = title.models.union(snippet.models).map { "model:" + $0 }
        let textTerms = prepared.searchTokens.union(aliases).union(modelTerms)
        return Double(queryTerms.intersection(textTerms).count) / Double(queryTerms.count)
    }

    private func classify(
        fields: [FieldText],
        subjectSatisfied: Bool,
        coveredSides: inout Set<String>
    ) -> Match {
        let combinedFolded = fields.map(\.folded).joined(separator: " ")
        let combinedMatch = fields.map(\.match).joined(separator: " ")
        let combinedPrepared = TopicFingerprint.prepare(combinedMatch)
        let combinedTokens = fields.reduce(into: Set<String>()) { $0.formUnion($1.prepared.tokens) }
        let combinedSearchTokens = fields.reduce(into: Set<String>()) { $0.formUnion($1.prepared.searchTokens) }
        let combinedAliases = fields.reduce(into: Set<String>()) { $0.formUnion($1.aliases) }
        let combinedIntents = fields.reduce(into: Set<String>()) { $0.formUnion($1.intents) }
        let combinedModels = fields.reduce(into: Set<String>()) { $0.formUnion($1.models) }

        guard !queryTopic.searchTokens.isEmpty, !combinedTokens.isEmpty else {
            return .offTopic
        }

        let textFacets = Self.facets(
            in: combinedFolded,
            tokens: combinedSearchTokens,
            intentsText: combinedMatch,
            intentsTokens: combinedPrepared.searchTokens
        )
        let evidence = combinedSearchTokens.union(combinedAliases)

        if !subjectSatisfied {
            let matched = comparisonSides.filter { side in
                if !side.models.isEmpty { return !side.models.isDisjoint(with: combinedModels) }
                return !side.anchors.isDisjoint(with: evidence)
            }
            if !comparisonSides.isEmpty {
                guard !matched.isEmpty else { return .offTopic }
            } else if !queryModels.isEmpty {
                guard !queryModels.isDisjoint(with: combinedModels) else { return .offTopic }
            } else {
                guard !queryAnchors.isDisjoint(with: evidence) else { return .offTopic }
                let shared = queryTopic.searchTokens.intersection(combinedSearchTokens)
                let aliases = queryAliases.intersection(combinedAliases)
                guard shared.count + aliases.count >= requiredShared
                        || (!queryFacets.metrics.isEmpty && !textFacets.metrics.isEmpty)
                        || !queryFacets.intents.isDisjoint(with: combinedIntents)
                        || !queryFacets.directions.isDisjoint(with: textFacets.directions)
                else { return .offTopic }
            }
            if !queryFacets.metrics.isEmpty, textFacets.metrics.isEmpty { return .offTopic }
        } else if !queryFacets.metrics.isEmpty, textFacets.metrics.isEmpty {
            return .offTopic
        }
        if statistic.isSpecific,
           !queryFacets.metrics.isEmpty,
           !textFacets.metrics.isEmpty,
           !statistic.acceptsText(combinedFolded) {
            return .metricMismatch
        }
        if metric.isSpecific, !metric.accepts(combinedFolded) { return .metricMismatch }
        if !queryYears.isEmpty {
            let years = ReaderAutoSearchFacets.years(in: combinedFolded)
            if !years.isEmpty, years.isDisjoint(with: queryYears) { return .metricMismatch }
        }
        guard Self.facetsAreCompatible(query: queryFacets, text: textFacets) else {
            return .metricMismatch
        }
        let matchedSides = comparisonSides.filter { side in
            if !side.models.isEmpty { return !side.models.isDisjoint(with: combinedModels) }
            return !side.anchors.isDisjoint(with: evidence)
        }
        coveredSides.formUnion(matchedSides.map(\.name))
        return .relevant
    }

    // MARK: - Facets

    private struct Facets: Sendable {
        let metrics: Set<ReaderAutoSearchMetricFamily>
        let directions: Set<ReaderAutoSearchMeasurement.Direction>
        let bases: Set<ReaderAutoSearchMeasurement.Basis>
        var intents: Set<String> = []
    }

    private static func facets(
        in text: String,
        tokens: Set<String>,
        intentsText: String? = nil,
        intentsTokens: Set<String>? = nil
    ) -> Facets {
        var result = Facets(metrics: ReaderAutoSearchFacets.metrics(in: text),
                            directions: ReaderAutoSearchFacets.directions(in: text),
                            bases: ReaderAutoSearchFacets.bases(in: text))
        result.intents = intents(
            in: intentsText ?? text,
            tokens: intentsTokens ?? tokens
        )
        return result
    }

    private static func intents(in text: String, tokens: Set<String>) -> Set<String> {
        var result: Set<String> = []
        for (family, words) in ReaderAutoSearchRelevanceLexicon.intentFamilies
        where contains(words, in: text, tokens: tokens) {
            result.insert(family)
        }
        return result
    }

    private static func facetsAreCompatible(query: Facets, text: Facets) -> Bool {
        if !query.bases.isEmpty, !text.bases.isEmpty, query.bases.isDisjoint(with: text.bases) {
            return false
        }
        if !query.metrics.isEmpty, !text.metrics.isEmpty,
           query.metrics.isDisjoint(with: text.metrics) {
            return false
        }
        if !query.directions.isEmpty, !text.directions.isEmpty,
           query.directions.isDisjoint(with: text.directions) {
            return false
        }
        return true
    }

    private static func contains(
        _ words: [String],
        in text: String,
        tokens: Set<String>
    ) -> Bool {
        words.contains { word in
            if word.contains(" ") {
                return word.split(separator: " ").allSatisfy { part in
                    tokens.contains("w:" + part.lowercased())
                }
            }
            if word.unicodeScalars.allSatisfy({ isASCIILetter($0) || isASCIIDigit($0) }) {
                return tokens.contains("w:" + word.lowercased())
            }
            return text.contains(word)
        }
    }

    // MARK: - Anchors and aliases

    private static func anchors(in tokens: Set<String>) -> Set<String> {
        tokens.filter { !isWeakToken($0) }
    }

    private static func isWeakToken(_ token: String) -> Bool {
        if token.hasPrefix("w:") {
            let word = String(token.dropFirst(2))
            if word.unicodeScalars.allSatisfy({ isASCIIDigit($0) }) { return true }
            return ReaderAutoSearchRelevanceLexicon.weakLatinWords.contains(word)
        }
        if token.hasPrefix("c:") {
            let word = String(token.dropFirst(2))
            return word.unicodeScalars.allSatisfy {
                ReaderAutoSearchRelevanceLexicon.weakHanCharacters.contains($0)
            }
        }
        return false
    }

    private static func canonicalAliases(in text: String, tokens: Set<String>) -> Set<String> {
        var found: Set<String> = []
        for group in ReaderAutoSearchRelevanceLexicon.aliasGroups {
            guard let canonical = group.first else { continue }
            let present = group.contains { word in
                if word.unicodeScalars.allSatisfy({ isASCIILetter($0) }) {
                    return tokens.contains("w:" + word.lowercased())
                }
                return text.contains(word)
            }
            if present { found.insert("alias:" + canonical) }
        }
        return found
    }

    /// "iPhone 17" and "iPhone17" are one model identity.
    private static func modelKeys(_ models: [String]) -> Set<String> {
        Set(models.map { model in
            model.lowercased().filter { $0.isLetter || $0.isNumber }
        })
    }

    private static func containsModel(_ model: String, in side: String) -> Bool {
        let modelKey = model.lowercased().filter { $0.isLetter || $0.isNumber }
        let normalized = side.filter { $0.isLetter || $0.isNumber }
        guard !modelKey.isEmpty else { return false }
        return normalized.contains(modelKey)
    }

    /// Bounded bilingual alias for the one product pair required by the
    /// subject rules. Word boundaries keep "Pineapple Intelligence" and
    /// "苹果 AIO" out while brackets and spacing fold to the same identity.
    private static func specialAliases(in text: String) -> Set<String> {
        let lower = fold(text)
        let patterns = [
            #"(?<![a-z0-9])apple\s+(?:ai|intelligence)(?![a-z0-9])"#,
            #"苹果\s*(?:ai|人工智能)(?![a-z0-9])"#,
        ]
        for pattern in patterns where lower.range(of: pattern, options: .regularExpression) != nil {
            return ["alias:apple-intelligence"]
        }
        return []
    }

    private static func requiredShared(for tokens: Set<String>) -> Int {
        guard !tokens.isEmpty else { return 0 }
        let share = Int((Double(tokens.count) / 3).rounded(.up))
        return min(tokens.count, max(pageRelevanceMinSharedTokens, share))
    }

    // MARK: - Normalization

    private static func fold(_ raw: String) -> String {
        ReaderAutoSearchSubject.fold(raw)
    }

    private static func isASCIILetter(_ scalar: Unicode.Scalar) -> Bool {
        (65...90).contains(scalar.value) || (97...122).contains(scalar.value)
    }

    private static func isASCIIDigit(_ scalar: Unicode.Scalar) -> Bool {
        (48...57).contains(scalar.value)
    }

    // MARK: - Constants

    private static let pageRelevanceMinSharedTokens = 2
    private static let maxCharacters = 8_000
    private static let maxModelCharacters = 600
}

// MARK: - Lexicon

/// Fixed, generic vocabulary: categories, not sample queries.
private enum ReaderAutoSearchRelevanceLexicon {
    static let intentFamilies: [(String, [String])] = [
        ("event", ["发布会", "发布", "召开", "举行", "定档", "亮相", "首发", "揭晓", "keynote", "launch", "unveil", "announce", "announcement"]),
        ("update", ["更新", "升级", "新版", "新版本", "版本", "补丁", "修订", "release notes", "releasenotes", "changelog", "update", "updates", "upgrade"]),
        ("progress", ["进展", "进度", "突破", "量产", "贯通", "装车", "落地", "测试", "中试", "milestone", "progress", "breakthrough", "pilot"]),
        ("forecast", ["预测", "预计", "预期", "展望", "前瞻", "forecast", "outlook", "expect", "expected", "projection"]),
        ("review", ["回顾", "复盘", "总结", "review", "recap", "retrospective"]),
        ("ranking", ["排名", "排行", "榜单", "名次", "ranking", "rank", "ranked"]),
        ("comparison", ["对比", "比较", "区别", "差异", "versus", "compare", "comparison"]),
    ]

    static let aliasGroups: [[String]] = [
        ["电脑", "pc", "pcs", "computer", "computers", "计算机"],
        ["手机", "phone", "phones", "smartphone", "smartphones"],
        ["汽车", "car", "cars", "vehicle", "vehicles", "auto"],
        ["芯片", "chip", "chips"],
        ["电池", "battery", "batteries"],
        ["电视", "tv", "television"],
        ["平板", "tablet", "tablets"],
        ["相机", "camera", "cameras"],
        ["手表", "watch", "watches"],
    ]

    static let weakWords: [String] = {
        var words: [String] = [
            "美国", "中国", "英国", "法国", "德国", "日本", "韩国", "印度", "俄罗斯",
            "欧洲", "欧盟", "亚洲", "北美", "南美", "非洲", "中东", "全球", "全国",
            "国内", "海外", "世界", "地区", "市场",
            "新闻", "消息", "报道", "分析", "展望", "周报", "日报", "月报", "回顾",
            "预测", "报告", "计划", "情况", "趋势", "变化", "影响", "最新",
            "价格售价均价报价价位单价成本费用", "销量销售额出货量交付量营业收入营收利润盈利份额占比市占率排名排行名次",
            "季度年度全年今年去年明年月度本月上月本周上周今天今日昨天昨日", "数据统计",
        ]
        words += ReaderAutoSearchFacets.yearOverYearWords
        words += ReaderAutoSearchFacets.monthOverMonthWords
        for (_, group) in ReaderAutoSearchFacets.directionWords { words += group }
        for (_, group) in intentFamilies { words.append(contentsOf: group) }
        return words
    }()

    static let weakHanCharacters: Set<Unicode.Scalar> = {
        var characters: Set<Unicode.Scalar> = []
        for word in weakWords {
            for scalar in word.unicodeScalars where scalar.value > 0x2E80 {
                characters.insert(scalar)
            }
        }
        return characters
    }()

    static let weakLatinWords: Set<String> = {
        var words = Set(weakWords.flatMap { $0.split(separator: " ").map(String.init) })
        words.formUnion([
            "price", "prices", "pricing", "cost", "costs", "fee", "fees", "sales", "shipment", "shipments",
            "revenue", "profit", "profits", "share", "volume", "units", "deliveries", "rank", "ranking",
            "today", "yesterday", "week", "month", "quarter", "year", "monthly", "quarterly", "annual",
            "q1", "q2", "q3", "q4", "vs", "up", "down", "the", "and", "in", "of", "by", "to",
            "us", "usa", "u.s", "u.s.a", "america", "american", "uk", "britain",
            "europe", "eu", "asia", "china", "chinese", "japan", "japanese",
            "korea", "korean", "india", "russia", "global", "worldwide",
            "national", "domestic", "overseas", "world", "market",
            "news", "report", "reports", "analysis", "outlook", "update", "updates",
            "latest", "data", "statistics", "index", "percent", "percentage",
        ])
        return words
    }()
}
