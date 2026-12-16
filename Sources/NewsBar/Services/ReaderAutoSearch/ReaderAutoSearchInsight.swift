import Foundation

/// One number that carries a unit.
///
/// A bare number is not a measurement. Model names ("iPhone 17"), years,
/// versions and ordinals are deliberately not extracted. The value is stored
/// as a magnitude; the literal sign and the nearest change word are kept
/// separately so "−10%" and "下降 10%" compare as the same drop.
struct ReaderAutoSearchMeasurement: Sendable, Equatable {
    enum UnitClass: String, Sendable, Equatable {
        case percent
        case percentagePoint
        case basisPoint
        case quantity
    }

    enum Basis: String, Sendable, Equatable {
        case yearOverYear
        case monthOverMonth
        case previousGeneration
    }

    enum Direction: String, Sendable, Equatable {
        case up
        case down
        case flat
    }

    let value: Double
    let unitClass: UnitClass
    /// Percent, percentage point and basis point stay distinct; an amount keeps
    /// its currency or physical unit, so ¥100 and $100 never match.
    let unitKey: String
    /// Only an explicit basis is recorded. An absent basis stays nil.
    let basis: Basis?
    /// The change word nearest this number, if any.
    let direction: Direction?
    /// True for a literal minus sign ("−10%").
    let isNegative: Bool
    let range: NSRange
    let metrics: Set<ReaderAutoSearchMetricFamily>
    let years: Set<Int>

    var isRate: Bool { unitClass != .quantity }

    var effectiveDirection: Direction? {
        isNegative ? .down : direction
    }
}

/// Small, categorical vocabularies used to compare a sentence with its source.
/// They name categories, not sample queries.
enum ReaderAutoSearchMetricFamily: String, Sendable, Equatable {
    case price
    case sales
    case shipments
    case revenue
    case profit
    case share
    case rank
}

enum ReaderAutoSearchFacets {
    static func metrics(in text: String) -> Set<ReaderAutoSearchMetricFamily> {
        let lower = text.lowercased()
        let words = words(in: lower)
        var result: Set<ReaderAutoSearchMetricFamily> = []
        for (family, list) in metricWords
        where list.contains(where: { contains($0, in: lower, words: words) }) {
            result.insert(family)
        }
        return result
    }

    static func directions(in text: String) -> Set<ReaderAutoSearchMeasurement.Direction> {
        let lower = text.lowercased()
        let words = words(in: lower)
        var result: Set<ReaderAutoSearchMeasurement.Direction> = []
        for (direction, list) in directionWords
        where list.contains(where: { contains($0, in: lower, words: words) }) {
            result.insert(direction)
        }
        return result
    }

    static func bases(in text: String) -> Set<ReaderAutoSearchMeasurement.Basis> {
        let lower = text.lowercased()
        let words = words(in: lower)
        var result: Set<ReaderAutoSearchMeasurement.Basis> = []
        if yearOverYearWords.contains(where: { contains($0, in: lower, words: words) }) {
            result.insert(.yearOverYear)
        }
        if monthOverMonthWords.contains(where: { contains($0, in: lower, words: words) }) {
            result.insert(.monthOverMonth)
        }
        if generationWords.contains(where: { lower.contains($0) }) { result.insert(.previousGeneration) }
        return result
    }

    static func years(in text: String) -> Set<Int> {
        guard let yearPattern else { return [] }
        let range = NSRange(text.startIndex..., in: text)
        var result: Set<Int> = []
        for match in yearPattern.matches(in: text, range: range) {
            guard let swiftRange = Range(match.range(at: 1), in: text),
                  let year = Int(text[swiftRange]) else { continue }
            result.insert(year)
        }
        return result
    }

    // MARK: - Vocabulary

    static let yearOverYearWords = [
        "同比", "较上年", "比上年", "去年同期", "较去年同期", "yoy",
        "year-on-year", "year over year", "from a year earlier", "from a year ago",
    ]

    static let monthOverMonthWords = [
        "环比", "较上月", "比上月", "较前月", "mom", "month-on-month",
        "month over month", "from the previous month",
    ]

    static let generationWords = ["比上一代", "较上一代", "比上代", "previous generation"]

    private static let metricWords: [(ReaderAutoSearchMetricFamily, [String])] = [
        (.price, [
            "价格", "售价", "均价", "报价", "价位", "单价", "成本", "费用",
            "price", "prices", "cost", "costs", "fee", "fees",
        ]),
        (.sales, [
            "销量", "交付", "sales", "deliveries", "volume",
        ]),
        (.shipments, ["出货量", "出货", "shipment", "shipments"]),
        (.revenue, ["销售额", "营收", "收入", "revenue"]),
        (.profit, ["利润", "盈利", "profit", "profits"]),
        (.share, ["份额", "占比", "市占率", "share"]),
        (.rank, ["排名", "排行", "名次", "rank", "ranking"]),
    ]

    static let directionWords: [(ReaderAutoSearchMeasurement.Direction, [String])] = [
        (.up, [
            "上涨", "上升", "增长", "增加", "走高", "提升", "涨",
            "rise", "rises", "rising", "rose", "increase", "increases",
            "increased", "growth", "grew", "gain", "higher",
        ]),
        (.down, [
            "下跌", "下降", "减少", "下滑", "走低", "降低", "跌",
            "fall", "falls", "fell", "drop", "drops", "dropped", "decline",
            "declines", "declined", "decrease", "decreased", "lower",
        ]),
        (.flat, ["持平", "不变", "稳定", "未变", "unchanged", "flat", "stable"]),
    ]

    private static let yearPattern = try? NSRegularExpression(
        pattern: "(?<!\\d)((?:19|20)\\d{2})(?!\\d)"
    )

    /// Latin words need boundaries; a Chinese word is a substring.
    private static func contains(_ word: String, in lower: String, words: Set<String>) -> Bool {
        if word.contains(" ") || word.contains("-") { return lower.contains(word) }
        if word.unicodeScalars.allSatisfy({ $0.isASCII }) { return words.contains(word) }
        return lower.contains(word)
    }

    private static func words(in lower: String) -> Set<String> {
        var result: Set<String> = []
        var current = ""
        for scalar in lower.unicodeScalars {
            if CharacterSet.alphanumerics.contains(scalar) {
                current.unicodeScalars.append(scalar)
            } else if !current.isEmpty {
                result.insert(current)
                current = ""
            }
        }
        if !current.isEmpty { result.insert(current) }
        return result
    }
}

/// Reads measured quantities out of one text.
///
/// Both Chinese and English forms are accepted, including Chinese numerals
/// ("百分之十八", "六百八十万台"), because publishers use them and a summary
/// legitimately rewrites them as "18%" and "680 万台". A number is matched as
/// a whole token, so "110.5%" is never read as "10.5%". Work is bounded by a
/// character cap and by fixed patterns; nothing here is recursive.
enum ReaderAutoSearchMeasures {
    static let maxCharacters = ReaderAutoSearchSummaryBuilder.maxSourceCharacters

    static func inText(_ text: String) -> [ReaderAutoSearchMeasurement] {
        let capped = String(text.prefix(maxCharacters))
        let folded = fold(capped)
        var result: [ReaderAutoSearchMeasurement] = []
        for sentence in sentences(folded) {
            result.append(contentsOf: measurements(in: sentence))
        }
        return result
    }

    static func fold(_ text: String) -> String {
        text.folding(options: [.widthInsensitive], locale: Locale(identifier: "en_US_POSIX"))
            .lowercased()
    }

    /// Sentence boundary: a full stop, not a comma. A number and its unit must
    /// stay in one sentence.
    static func sentences(_ text: String) -> [String] {
        text.replacingOccurrences(of: #"\.(?![0-9])"#, with: "。", options: .regularExpression)
            .components(separatedBy: CharacterSet(charactersIn: "。！？!?；;\n\r"))
            .map { $0.trimmingCharacters(in: .whitespaces) }
            .filter { !$0.isEmpty }
    }

    /// Clause boundary, for checking that each clause of a summary is rooted in
    /// a quoted source. Commas belong here, not in `sentences`.
    static func clauses(_ text: String) -> [String] {
        text.components(separatedBy: CharacterSet(charactersIn: "，,；;。！？!?;\n\r"))
            .flatMap { $0.components(separatedBy: ". ") }
            .map { $0.trimmingCharacters(in: .whitespaces) }
            .filter { !$0.isEmpty }
    }

    // MARK: - Patterns

    static func measurements(in sentence: String) -> [ReaderAutoSearchMeasurement] {
        var result: [ReaderAutoSearchMeasurement] = []
        let patterns: [(NSRegularExpression?, ReaderAutoSearchMeasurement.UnitClass, Bool)] = [
            (percentPattern, .percent, false), (chinesePercentPattern, .percent, false),
            (percentagePointPattern, .percentagePoint, false), (basisPointPattern, .basisPoint, false),
            (amountPattern, .quantity, false), (prefixedAmountPattern, .quantity, true),
        ]
        let ns = sentence as NSString
        let separators = CharacterSet(charactersIn: ",，:：")
        for (pattern, kind, prefix) in patterns {
            for match in matches(pattern, in: sentence, range: NSRange(location: 0, length: ns.length)) {
                func group(_ index: Int) -> String? { capture(match, at: index, text: sentence) }
                guard let raw = group(prefix ? 2 : 1), let parsed = parseValue(raw) else { continue }
                var key = kind.rawValue
                var scale = 1.0
                if kind == .quantity {
                    guard let unit = group(prefix ? 1 : 3), let canonical = unitKey(unit) else { continue }
                    key = canonical
                    scale = multiplierValue(group(prefix ? 3 : 2))
                }
                // nearest accepts a 20-unit gap. Leave room for the modifier
                // itself without rescanning an entire punctuation-free page.
                let lower = max(0, match.range.location - 48)
                let end = NSMaxRange(match.range)
                let upper = min(ns.length, end + 48)
                let before = ns.rangeOfCharacter(from: separators, options: .backwards,
                    range: NSRange(location: lower, length: match.range.location - lower))
                let start = before.location == NSNotFound ? lower : NSMaxRange(before)
                let after = ns.rangeOfCharacter(from: separators, options: [],
                    range: NSRange(location: end, length: upper - end))
                let stop = after.location == NSNotFound ? upper : after.location
                let clause = ns.substring(with: NSRange(location: start, length: stop - start))
                let local = NSRange(location: match.range.location - start, length: match.range.length)
                result.append(ReaderAutoSearchMeasurement(
                    value: parsed.magnitude * scale, unitClass: kind, unitKey: key,
                    basis: nearest(for: local, tokens: basisTokens(in: clause)),
                    direction: raw.hasPrefix("+") ? .up : nearest(for: local, tokens: directionTokens(in: clause)),
                    isNegative: parsed.negative, range: match.range,
                    metrics: ReaderAutoSearchFacets.metrics(in: clause),
                    years: ReaderAutoSearchFacets.years(in: clause)
                ))
            }
        }
        return result
    }

    // MARK: - Numbers

    private static func parseValue(_ raw: String?) -> (magnitude: Double, negative: Bool)? {
        guard let raw else { return nil }
        let normalized = raw.replacingOccurrences(of: "−", with: "-").replacingOccurrences(of: "负", with: "-")
        let negative = normalized.hasPrefix("-")
        let body = (negative || normalized.hasPrefix("+"))
            ? String(normalized.dropFirst())
            : normalized
        let value: Double?
        if let first = body.first, first.isASCII, first.isNumber {
            value = decimalValue(body)
        } else {
            value = chineseValue(body) ?? decimalValue(body)
        }
        guard let value, value.isFinite else { return nil }
        return (abs(value), negative)
    }

    static func decimalValue(_ raw: String) -> Double? {
        var value = raw.replacingOccurrences(of: "，", with: ",")
        if value.contains(","), !value.contains(".") {
            let parts = value.split(separator: ",", omittingEmptySubsequences: false)
            if parts.dropFirst().allSatisfy({ $0.count == 3 }), !parts[0].isEmpty {
                value = parts.joined()
            } else {
                value = value.replacingOccurrences(of: ",", with: ".")
            }
        } else if value.contains(",") {
            value = value.replacingOccurrences(of: ",", with: "")
        }
        return Double(value)
    }

    /// Zero through 亿, with an optional 点 fraction.
    static func chineseValue(_ raw: String) -> Double? {
        let digits: [Character: Int] = [
            "零": 0, "〇": 0, "一": 1, "二": 2, "两": 2, "三": 3, "四": 4,
            "五": 5, "六": 6, "七": 7, "八": 8, "九": 9,
        ]
        var total = 0.0
        var section = 0.0
        var current: Double?
        var fraction = ""
        var inFraction = false
        var sawSomething = false

        for character in raw {
            if character == "点" {
                inFraction = true
                continue
            }
            if inFraction {
                guard let digit = digits[character] else { return nil }
                fraction.append(String(digit))
                sawSomething = true
                continue
            }
            if let digit = digits[character] {
                current = Double(digit)
                sawSomething = true
                continue
            }
            switch character {
            case "十":
                section += (current ?? 1) * 10
            case "百":
                section += (current ?? 1) * 100
            case "千":
                section += (current ?? 1) * 1_000
            case "万":
                total += (section + (current ?? 0)) * 10_000
                section = 0
            case "亿":
                total = (total + section + (current ?? 0)) * 100_000_000
                section = 0
            default:
                return nil
            }
            current = nil
            sawSomething = true
        }
        guard sawSomething else { return nil }
        var value = total + section + (current ?? 0)
        if !fraction.isEmpty {
            guard let decimal = Double("0." + fraction) else { return nil }
            value += decimal
        }
        return value
    }

    // MARK: - Units

    private static func multiplierValue(_ raw: String?) -> Double {
        guard let raw else { return 1 }
        switch raw {
        case "亿": return 100_000_000
        case "万": return 10_000
        case "billion", "bn": return 1_000_000_000
        case "million": return 1_000_000
        default: return 1
        }
    }

    private static func unitKey(_ raw: String) -> String? {
        switch raw {
        case "美元", "美金", "usd", "dollar", "dollars", "$":
            return "amount:usd"
        case "元", "人民币", "rmb", "cny", "¥":
            return "amount:cny"
        case "港元", "港币", "hkd":
            return "amount:hkd"
        case "欧元", "eur", "€":
            return "amount:eur"
        case "英镑", "gbp", "£":
            return "amount:gbp"
        case "日元", "jpy":
            return "amount:jpy"
        default:
            return quantityUnitKeys.contains(raw) ? "unit:\(raw)" : nil
        }
    }

    /// Physical units only. Generic counters (个、种、家、项) are left out on
    /// purpose: "五种颜色" and "两家厂商" are prose, and reading "10.5 个" out
    /// of "10.5 个百分点" would invent a quantity.
    private static let quantityUnitKeys: Set<String> = [
        "台", "部", "辆", "架", "人", "吨", "升", "公里", "千米", "米", "瓦",
        "千瓦", "瓦时", "千瓦时", "毫安时", "小时", "分钟", "英寸", "寸",
        "gb", "tb", "mb", "unit", "units",
    ]

    // MARK: - Nearest basis / direction

    private static func basisTokens(
        in sentence: String
    ) -> [(ReaderAutoSearchMeasurement.Basis, NSRange)] {
        var result: [(ReaderAutoSearchMeasurement.Basis, NSRange)] = []
        for (basis, words) in [
            (ReaderAutoSearchMeasurement.Basis.yearOverYear, ReaderAutoSearchFacets.yearOverYearWords),
            (ReaderAutoSearchMeasurement.Basis.monthOverMonth, ReaderAutoSearchFacets.monthOverMonthWords),
            (ReaderAutoSearchMeasurement.Basis.previousGeneration, ReaderAutoSearchFacets.generationWords),
        ] {
            result.append(contentsOf: occurrences(of: words, in: sentence).map { (basis, $0) })
        }
        return result
    }

    private static func directionTokens(
        in sentence: String
    ) -> [(ReaderAutoSearchMeasurement.Direction, NSRange)] {
        var result: [(ReaderAutoSearchMeasurement.Direction, NSRange)] = []
        for (direction, words) in ReaderAutoSearchFacets.directionWords {
            result.append(contentsOf: occurrences(of: words, in: sentence).map { (direction, $0) })
        }
        return result
    }

    private static func occurrences(of words: [String], in sentence: String) -> [NSRange] {
        let ns = sentence as NSString
        var result: [NSRange] = []
        for word in words {
            var search = NSRange(location: 0, length: ns.length)
            while search.length > 0 {
                let found = ns.range(of: word, options: [], range: search)
                guard found.location != NSNotFound else { break }
                if word.first?.isASCII == true, !hasLatinBoundaries(ns, found) {
                    let next = found.location + max(1, found.length)
                    guard next < ns.length else { break }
                    search = NSRange(location: next, length: ns.length - next)
                    continue
                }
                result.append(found)
                let next = found.location + max(1, found.length)
                guard next < ns.length else { break }
                search = NSRange(location: next, length: ns.length - next)
            }
        }
        return result
    }

    private static func hasLatinBoundaries(_ text: NSString, _ range: NSRange) -> Bool {
        if range.location > 0 {
            guard let scalar = UnicodeScalar(text.character(at: range.location - 1)) else { return false }
            if CharacterSet.alphanumerics.contains(scalar) { return false }
        }
        let end = range.location + range.length
        if end < text.length {
            guard let scalar = UnicodeScalar(text.character(at: end)) else { return false }
            if CharacterSet.alphanumerics.contains(scalar) { return false }
        }
        return true
    }

    private static func nearest<T>(for range: NSRange, tokens: [(T, NSRange)]) -> T? {
        var best: (value: T, distance: Int, precedes: Bool)?
        for (value, tokenRange) in tokens {
            let precedes = tokenRange.location + tokenRange.length <= range.location
            let distance: Int
            if tokenRange.location >= range.location + range.length {
                distance = tokenRange.location - (range.location + range.length)
            } else if precedes {
                distance = range.location - (tokenRange.location + tokenRange.length)
            } else {
                distance = 0
            }
            let isBetter: Bool
            if let best {
                // Chinese puts the modifier before the figure ("同比上涨 10%").
                isBetter = distance < best.distance
                    || (distance == best.distance && precedes && !best.precedes)
            } else {
                isBetter = true
            }
            if isBetter { best = (value, distance, precedes) }
        }
        guard let best, best.distance <= 20 else { return nil }
        return best.value
    }

    // MARK: - Regex plumbing

    private static func matches(
        _ pattern: NSRegularExpression?,
        in sentence: String,
        range: NSRange
    ) -> [NSTextCheckingResult] {
        guard let pattern else { return [] }
        return pattern.matches(in: sentence, range: range)
    }

    private static func capture(_ match: NSTextCheckingResult, at index: Int, text: String) -> String? {
        guard index < match.numberOfRanges else { return nil }
        let range = match.range(at: index)
        guard range.location != NSNotFound, let swiftRange = Range(range, in: text) else { return nil }
        let value = String(text[swiftRange]).trimmingCharacters(in: .whitespaces)
        return value.isEmpty ? nil : value
    }

    private static let chineseNumeral = "负?[零〇一二两三四五六七八九十百千万亿点]{1,32}"
    private static let asciiNumeral = #"[-−+]?(?:[0-9]{1,3}(?:,[0-9]{3})++(?:\.[0-9]++)?|[0-9]++(?:[.,][0-9]++)?)"#

    private static let percentPattern = try? NSRegularExpression(
        pattern: "(?<![0-9.,])(\(asciiNumeral))\\s*(?:%|percent|per cent|pct)(?![a-z])",
        options: [.caseInsensitive]
    )

    private static let chinesePercentPattern = try? NSRegularExpression(
        pattern: "百分之\\s*(\(chineseNumeral)|\(asciiNumeral))",
        options: [.caseInsensitive]
    )

    private static let percentagePointPattern = try? NSRegularExpression(
        pattern: "(?<![0-9.,])(\(asciiNumeral)|\(chineseNumeral))\\s*"
            + "(?:个百分点|百分点|percentage\\s+points?|pp(?![a-z]))",
        options: [.caseInsensitive]
    )

    private static let basisPointPattern = try? NSRegularExpression(
        pattern: "(?<![0-9.,])(\(asciiNumeral)|\(chineseNumeral))\\s*"
            + "(?:个?基点|basis\\s+points?|bps?(?![a-z]))",
        options: [.caseInsensitive]
    )

    private static let amountPattern = try? NSRegularExpression(
        pattern: "(?<![0-9.,])(\(asciiNumeral)|\(chineseNumeral))\\s*"
            + "(?:(billion|million|bn|亿|万)\\s*)?"
            + "(美元|美金|人民币|港元|港币|欧元|英镑|日元|元|公里|千米|千瓦时|千瓦|瓦时|毫安时|"
            + "英寸|小时|分钟|台|部|辆|架|人|吨|升|米|瓦|寸|"
            + "dollars|dollar|units|unit|usd|cny|rmb|hkd|eur|gbp|jpy|gb|tb|mb)(?![a-z])",
        options: [.caseInsensitive]
    )

    private static let prefixedAmountPattern = try? NSRegularExpression(
        pattern: "([¥$€£])\\s*(\(asciiNumeral))\\s*(billion|million|bn|亿|万)?",
        options: [.caseInsensitive]
    )
}

/// One text, scanned once. It keeps the sentence boundaries (so a number and
/// its unit stay together) and the clause boundaries (so each clause can be
/// checked against the quotes). Every validator reuses this instead of
/// rescanning the same string.
struct ReaderAutoSearchScan: Sendable, Equatable {
    struct Sentence: Sendable, Equatable {
        let text: String
        let measures: [ReaderAutoSearchMeasurement]
        let metrics: Set<ReaderAutoSearchMetricFamily>
        let years: Set<Int>
        let directions: Set<ReaderAutoSearchMeasurement.Direction>
        let bases: Set<ReaderAutoSearchMeasurement.Basis>
    }

    let text: String
    let sentences: [Sentence]
    let tokens: Set<String>

    init(_ text: String) {
        self.text = text
        self.tokens = TopicFingerprint.prepare(text).tokens
        self.sentences = ReaderAutoSearchMeasures.sentences(ReaderAutoSearchMeasures.fold(text)).map { sentence in
            Sentence(
                text: sentence,
                measures: ReaderAutoSearchMeasures.measurements(in: sentence),
                metrics: ReaderAutoSearchFacets.metrics(in: sentence),
                years: ReaderAutoSearchFacets.years(in: sentence),
                directions: ReaderAutoSearchFacets.directions(in: sentence),
                bases: ReaderAutoSearchFacets.bases(in: sentence)
            )
        }
    }

    var measurements: [ReaderAutoSearchMeasurement] { sentences.flatMap(\.measures) }

    var metrics: Set<ReaderAutoSearchMetricFamily> {
        sentences.reduce(into: Set<ReaderAutoSearchMetricFamily>()) { $0.formUnion($1.metrics) }
    }

    var years: Set<Int> {
        sentences.reduce(into: Set<Int>()) { $0.formUnion($1.years) }
    }

    var directions: Set<ReaderAutoSearchMeasurement.Direction> {
        sentences.reduce(into: Set<ReaderAutoSearchMeasurement.Direction>()) { $0.formUnion($1.directions) }
    }

    var bases: Set<ReaderAutoSearchMeasurement.Basis> {
        sentences.reduce(into: Set<ReaderAutoSearchMeasurement.Basis>()) { $0.formUnion($1.bases) }
    }

}

/// Decides whether the point is actually stated by its own verified quotes.
///
/// All of a point's numbers must come from one sentence of one quote: moving a
/// number to another sentence, or combining numbers from two quotes, is
/// rejected. Within that sentence the number, its unit, an explicit basis, a
/// change direction, an explicit year and a common metric family must not
/// contradict the point. A point without numbers is checked only for a flat
/// contradiction, so a paraphrase of the quote is not punished.
enum ReaderAutoSearchEvidenceSupport {
    enum Outcome: Equatable {
        case supported
        /// A number is not stated by any single quoted sentence.
        case unsupportedNumber
        /// The quote states the number under a different basis, direction,
        /// year or metric.
        case incompatible
    }

    static func check(_ point: ReaderAutoSearchScan, sentence: ReaderAutoSearchScan.Sentence) -> Outcome {
        let required = point.measurements
        guard required.allSatisfy({ need in sentence.measures.contains { $0.value == need.value } }) else {
            return required.count == 1 && sentence.measures.contains { $0.unitKey == required[0].unitKey }
                ? .incompatible : .unsupportedNumber
        }
        guard point.years.isSubset(of: sentence.years), point.bases.isSubset(of: sentence.bases),
              point.metrics.isSubset(of: sentence.metrics) else { return .incompatible }
        if required.isEmpty {
            return point.directions.isSubset(of: sentence.directions) ? .supported : .incompatible
        }
        var available = sentence.measures
        for need in required {
            guard let index = available.firstIndex(where: { actual in
                actual.unitKey == need.unitKey && actual.value == need.value
                    && (need.basis == nil || need.basis == actual.basis)
                    && (need.effectiveDirection == nil || need.effectiveDirection == actual.effectiveDirection)
                    && (!actual.isNegative || need.effectiveDirection == .down)
                    && (!need.isNegative || actual.effectiveDirection == .down)
                    && (actual.metrics.isEmpty || need.metrics.isSubset(of: actual.metrics))
                    && (actual.years.isEmpty || need.years.isSubset(of: actual.years))
            }) else { return .incompatible }
            available.remove(at: index)
        }
        return .supported
    }
}

enum ReaderAutoSearchConflictDetector {
    /// Two verified facts that state the same metric and period in the same
    /// sentence shape with different numbers are a conflict even when the model
    /// forgot to report one.
    static func detect(
        _ facts: [(index: Int, scan: ReaderAutoSearchScan)],
        language: AppLanguage
    ) -> [EvidenceConflict] {
        guard facts.count >= 2 else { return [] }
        var seen: [String: (index: Int, measure: ReaderAutoSearchMeasurement)] = [:]
        var result: [EvidenceConflict] = []
        for fact in facts {
            for sentence in fact.scan.sentences {
                guard sentence.measures.count == 1, let measure = sentence.measures.first,
                      sentence.metrics.count == 1, sentence.directions.count <= 1,
                      sentence.bases.count <= 1, sentence.years.count <= 1,
                      !sentence.bases.isEmpty || !sentence.years.isEmpty ||
                        sentence.text.range(of: #"首周|首月|[0-9一二三四五六七八九十]+月|季度|半年|first week"#,
                                            options: .regularExpression) != nil,
                      let range = Range(measure.range, in: sentence.text) else { continue }
                // Only erase the measured span, never the model, date or region.
                var shape = sentence.text.replacingCharacters(in: range, with: "#")
                for (_, words) in ReaderAutoSearchFacets.directionWords {
                    for word in words where shape.contains(word) {
                        let pattern = word.first?.isASCII == true ? "\\b\(word)\\b" : word
                        shape = shape.replacingOccurrences(of: pattern, with: "~", options: .regularExpression)
                    }
                }
                let key = measure.unitKey + ":" + shape.split(whereSeparator: \.isWhitespace).joined(separator: " ")
                guard let other = seen[key] else {
                    seen[key] = (fact.index, measure)
                    continue
                }
                guard other.index != fact.index else { continue }
                let opposite = other.measure.effectiveDirection != nil && measure.effectiveDirection != nil
                    && other.measure.effectiveDirection != measure.effectiveDirection
                guard other.measure.value != measure.value || opposite ||
                        other.measure.isNegative != measure.isNegative else { continue }
                let indices = [other.index, fact.index].sorted()
                guard !result.contains(where: { $0.indices == indices }) else { continue }
                result.append(
                    EvidenceConflict(
                        claim: language == .en
                            ? "Two sources state different numbers for the same metric and period."
                            : "两个来源对同一指标、同一时期给出了不同数字。",
                        indices: indices,
                        note: language == .en
                            ? "Checked automatically from two verified quotes."
                            : "由两条已验证引文自动核验。"
                    )
                )
                if result.count >= ReaderAutoSearchSummaryBuilder.maxConflicts { return result }
            }
        }
        return result
    }

}

/// Decides whether page text carries the question's measured claim.
///
/// It is a veto, not a requirement: a page with no measurement at all is not
/// rejected here. It fails only when the text offers the same measure with a
/// different number, or the same number with a different unit or explicit
/// basis. "110.5%" can never be read as "10.5%".
struct ReaderAutoSearchMetricCheck: Sendable, Equatable {
    private let claims: [ReaderAutoSearchMeasurement]
    private let statistic: ReaderAutoSearchStatisticCheck

    init(question: String) {
        let safe = AISearchPrompts.sanitize(question, limit: 500)
        claims = ReaderAutoSearchMeasures.inText(safe)
        statistic = ReaderAutoSearchStatisticCheck(question: safe)
    }

    var isSpecific: Bool { !claims.isEmpty }

    func accepts(_ text: String) -> Bool {
        guard accepts(ReaderAutoSearchMeasures.inText(text)) else { return false }
        return statistic.acceptsText(text)
    }

    func acceptsStatisticText(_ text: String) -> Bool {
        statistic.acceptsText(text)
    }

    func acceptsClaimObject(_ text: String) -> Bool {
        statistic.acceptsClaim(text)
    }

    func accepts(_ measures: [ReaderAutoSearchMeasurement]) -> Bool {
        guard !claims.isEmpty else { return true }
        guard !measures.isEmpty else { return true }
        for claim in claims {
            if measures.contains(where: { isMatch(claim, $0) }) { continue }
            if measures.contains(where: { isConflict(claim, $0) }) { return false }
        }
        return true
    }

    private func isMatch(
        _ claim: ReaderAutoSearchMeasurement,
        _ measure: ReaderAutoSearchMeasurement
    ) -> Bool {
        guard claim.unitKey == measure.unitKey, sameValue(claim.value, measure.value) else {
            return false
        }
        if let lhs = claim.effectiveDirection, let rhs = measure.effectiveDirection, lhs != rhs { return false }
        if claim.isNegative != measure.isNegative,
           claim.effectiveDirection != .down || measure.effectiveDirection != .down { return false }
        if !claim.metrics.isEmpty, !measure.metrics.isEmpty, claim.metrics.isDisjoint(with: measure.metrics) {
            return false
        }
        if !claim.years.isEmpty, !measure.years.isEmpty, claim.years != measure.years { return false }
        guard let claimBasis = claim.basis, let measureBasis = measure.basis else { return true }
        return claimBasis == measureBasis
    }

    private func isConflict(
        _ claim: ReaderAutoSearchMeasurement,
        _ measure: ReaderAutoSearchMeasurement
    ) -> Bool {
        if claim.unitKey == measure.unitKey {
            if !sameValue(claim.value, measure.value) {
                return compatibleForConflict(claim.basis, measure.basis)
            }
            return !isMatch(claim, measure)
        }
        // Same number under a different rate unit: 10.5% vs 10.5 percentage
        // points vs 10.5 basis points are three different units.
        return (claim.isRate && measure.isRate ||
                claim.unitKey.hasPrefix("amount:") && measure.unitKey.hasPrefix("amount:"))
            && sameValue(claim.value, measure.value)
    }

    private func compatibleForConflict(
        _ claim: ReaderAutoSearchMeasurement.Basis?,
        _ measure: ReaderAutoSearchMeasurement.Basis?
    ) -> Bool {
        guard let claim else { return true }
        guard let measure else { return true }
        return claim == measure
    }

    private func sameValue(_ lhs: Double, _ rhs: Double) -> Bool {
        lhs == rhs
    }
}

/// Keeps explicit statistical objects apart: a price index is not an average
/// selling price, even when the value, direction, period and unit coincide.
struct ReaderAutoSearchStatisticCheck: Sendable, Equatable {
    private let objects: Set<String>

    init(question: String) {
        let safe = AISearchPrompts.sanitize(question, limit: 500)
        objects = Self.objects(in: safe)
    }

    var isSpecific: Bool { !objects.isEmpty }

    func acceptsText(_ text: String) -> Bool {
        guard !objects.isEmpty else { return true }
        let found = Self.objects(in: text)
        return !found.isDisjoint(with: objects)
    }

    /// A point may omit the object it is talking about, but must not name a
    /// different one.
    func acceptsClaim(_ text: String) -> Bool {
        guard !objects.isEmpty else { return true }
        let found = Self.objects(in: text)
        if found.isEmpty { return true }
        return !found.isDisjoint(with: objects)
    }

    static func objects(in text: String) -> Set<String> {
        let lower = ReaderAutoSearchSubject.fold(text)
        let words = Set(
            lower.split { !($0.isLetter || $0.isNumber) }.map(String.init)
        )
        var result: Set<String> = []
        if lower.contains("指数") || words.contains("index")
            || words.contains("cpi") || words.contains("ppi") {
            result.insert("index")
        }
        if lower.contains("平均售价") || lower.contains("平均销售价格")
            || lower.contains("平均销售价") || lower.contains("平均价格")
            || lower.contains("平均单价") || lower.contains("均价")
            || words.contains("asp") || lower.contains("average selling price")
            || lower.contains("average price") {
            result.insert("averagePrice")
        }
        if lower.contains("起售价") || lower.contains("起售价格")
            || lower.contains("起价") || lower.contains("starting price")
            || lower.contains("base price") {
            result.insert("startingPrice")
        }
        if lower.contains("零售价") || lower.contains("零售价格")
            || lower.contains("retail price") {
            result.insert("retailPrice")
        }
        if lower.contains("批发价") || lower.contains("批发价格")
            || lower.contains("wholesale price") {
            result.insert("wholesalePrice")
        }
        if lower.contains("成交价") || lower.contains("成交价格")
            || lower.contains("transaction price") {
            result.insert("transactionPrice")
        }
        if lower.contains("指导价") || lower.contains("官方售价")
            || lower.contains("标价") || lower.contains("list price")
            || lower.contains("msrp") {
            result.insert("listPrice")
        }
        if lower.contains("二手价") || lower.contains("二手价格")
            || lower.contains("resale price") {
            result.insert("secondhandPrice")
        }
        return result
    }
}

/// Decides whether a point adds anything beyond the question and the leading
/// result, and whether that addition is rooted in a real quote.
///
/// Two bounded rules stop a summary from using an unrelated genuine quote:
/// every clause must share a token with some quote, and the point's novel
/// (non-numeric, non-shell) words must share a token with a quote. A pure
/// paraphrase has no novel words; a "据数据显示" wrapper has only shell words
/// and gains nothing.
struct ReaderAutoSearchIncrementCheck: Sendable, Equatable {
    private let knownTokens: Set<String>
    private let knownMeasures: [ReaderAutoSearchMeasurement]
    private let hasReference: Bool
    private let queryModels: Set<String>

    init(question: String, leadTitle: String = "") {
        let safeQuestion = AISearchPrompts.sanitize(question, limit: 500)
        let safeLead = ReaderAutoSearchSummaryBuilder.promptReference(leadTitle)
        let reference = (safeQuestion + " " + safeLead)
            .trimmingCharacters(in: .whitespacesAndNewlines)
        knownTokens = TopicFingerprint.prepare(reference).tokens
        knownMeasures = ReaderAutoSearchMeasures.inText(reference)
        hasReference = !knownTokens.isEmpty
        queryModels = Self.models(in: safeQuestion)
    }

    private static func models(in text: String) -> Set<String> {
        Set(ReaderAutoSearchIntentDetector.productModels(in: text, limit: 500).map {
            $0.lowercased().filter { $0.isLetter || $0.isNumber }
        })
    }

    func namesQueryModel(_ text: String) -> Bool {
        !queryModels.isEmpty && !queryModels.isDisjoint(with: Self.models(in: text))
    }

    func addsInformation(
        _ point: ReaderAutoSearchScan, evidence: ReaderAutoSearchScan.Sentence,
        relevance: ReaderAutoSearchRelevance? = nil, comparison: ReaderAutoSearchScan? = nil,
        subjectApproved: Bool = false
    ) -> Bool {
        let quoteTokens = TopicFingerprint.prepare(evidence.text).tokens
        guard isGrounded(point, sentence: evidence, quoteTokens: quoteTokens) else { return false }
        guard Self.preservesQualifiers(point: point.text, evidence: evidence.text) else { return false }
        guard hasReference else { return true }
        // The page gate also checks basis and direction. Only its topic veto
        // applies here: the sentence's own measurements were checked above.
        if let relevance, relevance.classify(evidence.text) == .offTopic {
            if subjectApproved && relevance.hasContextualSubject {
                // Quote-context validation already established that this
                // sentence belongs to the asked subject (or inherits it from
                // the immediately preceding sentence in the same paragraph).
            } else {
                let models: Set<String> = queryModels.isEmpty ? [] : Self.models(in: evidence.text)
                if !models.isEmpty && models.isDisjoint(with: queryModels) {
                    // A separate product can supply a parallel statistic only
                    // alongside an already supported result for the queried model.
                    guard let comparison, !point.metrics.isEmpty, point.metrics == comparison.metrics,
                          !point.bases.isEmpty, point.bases == comparison.bases,
                          point.years == comparison.years,
                          !point.measurements.isEmpty,
                          point.measurements.map(\.unitKey) == comparison.measurements.map(\.unitKey)
                    else { return false }
                } else if models.isEmpty && !Self.hasCauseSignal(point.text) {
                    return false
                }
            }
        }
        let novel = point.tokens.intersection(quoteTokens)
            .subtracting(knownTokens)
            .subtracting(Self.shellTokens)
            .subtracting(Self.rewordingTokens)
            .filter { !Self.isNumericToken($0) }
        let hasNewMeasure = point.measurements.contains { measure in
            !knownMeasures.contains {
                $0.unitKey == measure.unitKey && $0.value == measure.value
            }
        }
        if hasNewMeasure { return true }
        guard !novel.isEmpty else { return false }
        if Self.hasCauseSignal(point.text), novel.count >= 3 { return true }
        let ratio = Double(novel.count) / Double(point.tokens.count)
        return novel.count >= 3 && ratio >= 0.30
    }

    // MARK: - Qualifier preservation

    /// Rejects a point that strengthens or widens the quoted sentence:
    /// possibility becomes certainty, a negation is dropped, a temporal
    /// "after" becomes a cause, a partial scope becomes universal, or an
    /// impact claim is moved to another object or time.
    static func preservesQualifiers(point: String, evidence: String) -> Bool {
        let pointFolded = ReaderAutoSearchSubject.fold(point)
        let evidenceFolded = ReaderAutoSearchSubject.fold(evidence)
        let evidenceClauses = Self.qualifierClauses(evidenceFolded)
        guard !evidenceClauses.isEmpty else { return false }
        let pointClauses = Self.qualifierClauses(pointFolded)
        for pointClause in pointClauses where !pointClause.isEmpty {
            let pointHasNegation = Self.containsPattern(negationPattern, in: pointClause)
            let pointHasHedge = Self.containsPattern(hedgePattern, in: pointClause)
            let pointMarkers = Self.containsQualifierMarker(pointClause)
            let pointTokens = Self.alignmentTokens(of: pointClause)
            let pointClaimTokens = Self.claimTokens(of: pointClause)
            let aligned: [String]
            if pointTokens.isEmpty {
                aligned = evidenceClauses
            } else {
                let overlaps = evidenceClauses.map { clause in
                    (clause, pointTokens.intersection(Self.alignmentTokens(of: clause)).count)
                }
                let best = overlaps.map(\.1).max() ?? 0
                guard best > 0 else {
                    if pointMarkers || Self.hasCauseSignal(pointClause)
                        || evidenceClauses.contains(where: Self.containsQualifierMarker) {
                        return false
                    }
                    continue
                }
                aligned = overlaps.filter { $0.1 == best }.map(\.0)
            }
            guard !aligned.isEmpty else { return false }

            let alignedNegated = aligned.filter { Self.containsPattern(negationPattern, in: $0) }
            if pointHasNegation {
                guard !alignedNegated.isEmpty else { return false }
            } else if !alignedNegated.isEmpty, alignedNegated.count == aligned.count {
                if alignedNegated.contains(where: {
                    Self.dropsNegation(pointClaimTokens: pointClaimTokens, evidenceClause: $0)
                }) {
                    return false
                }
            }
            if Self.containsPattern(impactNegationPattern, in: pointClause),
               !aligned.contains(where: { Self.containsPattern(impactNegationPattern, in: $0) }) {
                return false
            }
            if !pointHasHedge,
               aligned.contains(where: {
                   Self.dropsHedge(pointClaimTokens: pointClaimTokens, evidenceClause: $0)
               }) {
                return false
            }
            for marker in Self.strongMarkers where Self.containsPattern(marker, in: pointClause) {
                if !aligned.contains(where: { Self.containsPattern(marker, in: $0) }) {
                    return false
                }
            }
            if Self.hasCauseSignal(pointClause),
               !aligned.contains(where: { Self.hasCauseSignal($0) }) {
                return false
            }
            for marker in Self.universalMarkers where Self.containsPattern(marker, in: pointClause) {
                if !aligned.contains(where: { Self.containsPattern(marker, in: $0) }) {
                    return false
                }
            }
            for marker in Self.timeRegionMarkers where Self.containsMarker(marker, in: pointClause) {
                if !aligned.contains(where: { Self.containsMarker(marker, in: $0) }) {
                    return false
                }
            }
        }
        return true
    }

    private static func qualifierClauses(_ text: String) -> [String] {
        let separators = CharacterSet(charactersIn: "，,；;。！？!?;\n\r")
        var result: [String] = []
        let contrastPattern = #"(?:但是|但|然而|却|不过|而(?!且)|\b(?:but|while|whereas|however|although|though)\b)"#
        for piece in text.components(separatedBy: separators) {
            let split = piece.replacingOccurrences(
                of: contrastPattern, with: "\u{001F}", options: .regularExpression
            ).components(separatedBy: "\u{001F}")
            for part in split {
                let trimmed = part.trimmingCharacters(in: .whitespacesAndNewlines)
                if !trimmed.isEmpty { result.append(trimmed) }
            }
        }
        return result
    }

    private static func containsPattern(_ pattern: String, in text: String) -> Bool {
        text.range(of: pattern, options: .regularExpression) != nil
    }

    private static func containsMarker(_ marker: String, in text: String) -> Bool {
        if marker.unicodeScalars.allSatisfy({ $0.isASCII }) {
            let escaped = NSRegularExpression.escapedPattern(for: marker)
            let pattern = "(?<![a-z0-9])\(escaped)(?![a-z0-9])"
            return containsPattern(pattern, in: text)
        }
        return text.contains(marker)
    }

    private static func containsQualifierMarker(_ clause: String) -> Bool {
        if Self.containsPattern(negationPattern, in: clause) { return true }
        if Self.containsPattern(impactNegationPattern, in: clause) { return true }
        if Self.containsPattern(hedgePattern, in: clause) { return true }
        if strongMarkers.contains(where: { Self.containsPattern($0, in: clause) }) { return true }
        if universalMarkers.contains(where: { Self.containsPattern($0, in: clause) }) { return true }
        if timeRegionMarkers.contains(where: { Self.containsMarker($0, in: clause) }) { return true }
        return Self.hasCauseSignal(clause)
    }

    private static func alignmentTokens(of clause: String) -> Set<String> {
        let tokens = TopicFingerprint.prepare(clause).tokens
        return tokens.filter {
            !shellTokens.contains($0)
                && !rewordingTokens.contains($0)
                && !isNumericToken($0)
                && !qualifierVocabTokens.contains($0)
        }
    }

    private static func claimTokens(of clause: String) -> Set<String> {
        let tokens = TopicFingerprint.prepare(clause).tokens
        return tokens.filter {
            !shellTokens.contains($0) && !rewordingTokens.contains($0) && !isNumericToken($0)
        }
    }

    private static func dropsNegation(
        pointClaimTokens: Set<String>, evidenceClause: String
    ) -> Bool {
        guard let negationRegex else { return false }
        let ns = evidenceClause as NSString
        guard let match = negationRegex.firstMatch(
            in: evidenceClause, range: NSRange(location: 0, length: ns.length)
        ), let range = Range(match.range, in: evidenceClause) else { return false }
        let tail = String(evidenceClause[range.lowerBound...])
        return !claimTokens(of: tail).isDisjoint(with: pointClaimTokens)
    }

    private static func dropsHedge(
        pointClaimTokens: Set<String>, evidenceClause: String
    ) -> Bool {
        guard let hedgeRegex else { return false }
        let ns = evidenceClause as NSString
        guard let match = hedgeRegex.firstMatch(
            in: evidenceClause, range: NSRange(location: 0, length: ns.length)
        ), let range = Range(match.range, in: evidenceClause) else { return false }
        let tail = String(evidenceClause[range.lowerBound...])
        return !claimTokens(of: tail).isDisjoint(with: pointClaimTokens)
    }

    private static let negationPattern = #"尚未|还未|仍未|并未|未曾|还没|没有|没能|没|无法|并非|并无|绝无|不再|避免|取消|拒绝|否认|缺少|缺乏|未(?!来)|不(?=受|会|能|是|再|需|用|必|可|要|予|影响|包括|适用|支持|具备|存在|提供|开放|完成|延期|确定)|\b(?:not|no|never|none|neither|nor|without|unaffected|cannot|can't|won't|wouldn't|shouldn't|doesn't|didn't|isn't|aren't|wasn't|weren't|hasn't|haven't|hadn't|fail(?:ed|s)?\s+to|unable\s+to|no\s+longer|nothing)\b"#

    private static let negationRegex = try? NSRegularExpression(pattern: negationPattern)

    private static let impactNegationPattern = #"不受影响|未受影响|没有受到影响|没有影响|无影响|不影响|不会影响|不受波及|毫发无损|安然无恙|毫发无伤|毫无影响|不受任何影响|\b(?:unaffected|not affected|unharmed|no impact|no effect|no effects|without impact|without effect|nothing (?:else )?was affected|did not affect|does not affect)\b"#

    private static let hedgePattern = #"可能|或将|或许|也许|预计|预估|预期|有望|疑似|似乎|据传|传闻|据说|据称|恐|估计|推测|计划|拟|打算|定档|定于|将于|将会|将在|将(?=在|于|会|推|发|举|上|开|宣|实|达|超|完|到|有|迎|进|面|继续)|或(?=更新|发布|推出|增长|下降|延期|上市|调整|提升|增加|减少|降|涨)|暂定|未定|不确定|尚未|还未|仍未|并未|未曾|还没|大约|约(?=[0-9一二三四五六七八九十百千万])|\b(?:may|might|could|possibly|probably|likely|possible|expected|expectedly|reportedly|rumou?red|plans? to|planning to|aims? to|scheduled to|will|would|apparently|seems? to|not yet)\b"#

    private static let hedgeRegex = try? NSRegularExpression(pattern: hedgePattern)

    private static let strongMarkers: [String] = [
        "(?<![不未])确定", "(?<![不])肯定", "(?<![不])一定", "必然", "必将",
        "无疑", "显然", "已经", "正式", "证实", "确认",
        "(?<![不])完全", "(?<![不])彻底",
        "已(?=完成|发布|上线|开放|推出|启动|结束|上市|实现|证实|确认|将|于)",
        #"\b(?:definitely|certainly|confirmed|proven|proves?|already|completed|has been|have been|had been)\b"#,
    ]

    private static let universalMarkers: [String] = [
        "所有", "全部", "全都", "一律", "皆", "每一个?", "任何", "全体",
        "整体", "普遍", "始终", "总是", "从来", "毫无", "无一",
        #"\b(?:all|every|each|always|never|any|everyone|everything|entire|entirely|completely|fully|no one|nothing)\b"#,
    ]

    private static let timeRegionMarkers: [String] = [
        "今天", "今日", "昨天", "昨日", "明天", "明日", "前天", "本周", "上周",
        "下周", "本月", "上月", "下月", "今年", "去年", "明年", "前年",
        "本季度", "上季度", "下季度", "一季度", "二季度", "三季度", "四季度",
        "第一季度", "第二季度", "第三季度", "第四季度", "上半年", "下半年",
        "同期", "月初", "月底", "年初", "年底", "年末", "周末", "当前",
        "目前", "近期", "近日", "日前", "此前", "随后", "稍后", "未来", "过去",
        "中国", "美国", "英国", "法国", "德国", "日本", "韩国", "印度",
        "俄罗斯", "欧洲", "欧盟", "亚洲", "北美", "南美", "非洲", "中东",
        "全球", "全国", "国内", "海外", "世界", "大陆", "香港", "台湾",
        "澳门", "东南亚", "拉美",
        "today", "yesterday", "tomorrow", "week", "month", "year", "quarter",
        "morning", "afternoon", "evening", "now", "currently", "recently",
        "soon", "later", "earlier", "us", "usa", "china", "chinese", "america",
        "american", "uk", "britain", "europe", "eu", "japan", "korea", "india",
        "russia", "asia", "global", "worldwide", "domestic", "overseas",
    ]

    private static let qualifierVocabTokens: Set<String> = {
        let vocabulary = """
        不受影响 未受影响 没有受到影响 没有影响 无影响 不影响 不会影响 不受波及 毫无影响
        可能 或将 或许 也许 预计 预估 预期 有望 疑似 似乎 据传 传闻 据说 据称 估计 推测
        计划 原计划 按计划 打算 将于 将会 将在 暂定 未定 不确定 尚未 还未 仍未 并未 未能
        还没 已经 正式 证实 确认 确定 肯定 一定 必然 必将 无疑 显然 完全 彻底 大约
        尚未完成 已经完成 因为 由于 原因 所以 因此 导致 使得 引发 推高 推高了 推动 带动
        受 归因于 所有 全部 全都 一律 皆 任何 全体 整体 普遍 始终 总是 从来 毫无 无一
        一些 部分 某些 有些 若干 少数 多数 大多 多家 仅 只 个别 至少 至多
        今天 今日 昨天 昨日 明天 明日 本周 上周 下周 本月 上月 下月 今年 去年 明年
        本季度 上季度 下季度 一季度 二季度 三季度 四季度 第一季度 第二季度 第三季度
        第四季度 上半年 下半年 同期 月初 月底 年初 年底 年末 周末 当前 目前 近期 近日
        日前 此前 随后 稍后 未来 过去 中国 美国 英国 法国 德国 日本 韩国 印度 俄罗斯
        欧洲 欧盟 亚洲 北美 南美 非洲 中东 全球 全国 国内 海外 世界 大陆 香港 台湾
        澳门 东南亚 拉美
        not no never none neither nor without unaffected cannot can't won't wouldn't shouldn't
        doesn't didn't isn't aren't wasn't weren't hasn't haven't hadn't unable fail failed
        other others another all every each always any everyone everything entire entirely
        completely fully nothing some several certain a few many most partly partially only
        just at least up to around about today yesterday tomorrow week month year quarter
        morning afternoon evening now currently recently soon later earlier us usa china
        chinese america american uk britain europe eu japan korea india russia asia global
        worldwide domestic overseas due because caused by driven following while whereas
        however although though but already expected possibly probably likely may might
        could would will should reportedly apparently seems seem plan plans planning aims
        aim scheduled to of on in from as result attributed that this the and or was were
        is are be been has have had more than new
        """
        return TopicFingerprint.prepare(vocabulary).tokens
    }()

    // MARK: - Grounding

    private func isGrounded(
        _ point: ReaderAutoSearchScan, sentence: ReaderAutoSearchScan.Sentence, quoteTokens: Set<String>
    ) -> Bool {
        let uncertain = #"可能|预计|或将|据传|传闻|尚未|有望|疑似|或许|预测|估计|据称|或(?=更新|发布|增长|下降)|\b(may|might|could|expected|reportedly|rumou?red|forecast)\b"#
        if sentence.text.range(of: uncertain, options: .regularExpression) != nil,
           point.text.lowercased().range(of: uncertain, options: .regularExpression) == nil { return false }
        guard !point.tokens.isDisjoint(with: quoteTokens) else { return false }
        let causal = Self.hasCauseSignal(sentence.text)
        let numeric = !point.measurements.isEmpty
        for part in point.sentences {
            var unmeasured = part.text
            for measure in part.measures.sorted(by: { $0.range.location > $1.range.location }) {
                guard let range = Range(measure.range, in: unmeasured) else { return false }
                unmeasured.replaceSubrange(range, with: " ")
            }
            let identifiers = TopicFingerprint.prepare(unmeasured).tokens.filter {
                $0.contains { $0.isASCII && $0.isNumber }
            }
            guard identifiers.isSubset(of: quoteTokens) else { return false }
        }
        for clause in ReaderAutoSearchMeasures.clauses(point.text) {
            let tokens = TopicFingerprint.prepare(clause).tokens.subtracting(Self.shellTokens)
                .filter { !Self.isNumericToken($0) }
            guard !tokens.isEmpty else { continue }
            if Self.hasCauseSignal(clause) {
                guard causal else { return false }
                let detail = tokens.subtracting(Self.rewordingTokens).subtracting(knownTokens)
                guard !detail.isDisjoint(with: quoteTokens) else { return false }
                if let verb = clause.range(of: "推动|推高|导致|带动|引发", options: .regularExpression) {
                    let subject = String(clause[..<verb.lowerBound]).replacingOccurrences(
                        of: "^(主要)?(由于|因为|受|因)?", with: "", options: .regularExpression
                    )
                    let words = TopicFingerprint.prepare(subject).tokens.subtracting(Self.shellTokens)
                    if !words.isEmpty && words.isDisjoint(with: quoteTokens) { return false }
                    if subject.count >= 2, subject.prefix(2).allSatisfy({ !$0.isASCII }),
                       !sentence.text.contains(String(subject.prefix(2))) { return false }
                }
            }
            if tokens.isDisjoint(with: quoteTokens) {
                guard numeric, tokens.isSubset(of: Self.rewordingTokens) else { return false }
            }
        }
        return true
    }

    private static func isNumericToken(_ token: String) -> Bool {
        let body: String
        if token.hasPrefix("w:") || token.hasPrefix("c:") {
            body = String(token.dropFirst(2))
        } else {
            body = token
        }
        guard !body.isEmpty else { return false }
        return body.allSatisfy { $0.isNumber || $0 == "." || $0 == "," }
    }

    private static func hasCauseSignal(_ text: String) -> Bool {
        let lower = text.lowercased()
        return [
            "因为", "由于", "导致", "推动", "带动", "原因", "因素", "归因",
            "使得", "引发", "推高", "受关税", "受需求",
            "because", "due to", "driven by", "as a result", "attributed to",
            "caused by", "following",
        ].contains { lower.contains($0) }
    }

    private static let rewordingTokens = TopicFingerprint.prepare(
        "同比增长 同比上涨 同比上升 同比增加 同比下跌 同比下降 同比下滑 环比增长 环比上涨 环比下降 价格上涨 售价上升 增幅 达到 推动 带动 导致 因素 原因 主要 rose increased growth grew fell declined"
    ).tokens

    /// Attribution and appearance words. They are not information on their own.
    private static let shellTokens: Set<String> = {
        let han = [
            "据数", "数据", "据显", "显示", "报告", "消息", "分析", "认为",
            "表示", "指出", "报道", "据悉", "表明", "介绍", "此外", "同时",
            "另外", "总体", "来看",
        ]
        let latin = [
            "report", "reports", "data", "shows", "showing", "according",
            "says", "said", "notes", "also", "meanwhile",
        ]
        return Set(han.map { "c:" + $0 } + latin.map { "w:" + $0 })
    }()
}
