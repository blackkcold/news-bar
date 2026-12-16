import Foundation

/// The named product/person/entity a question is about.
///
/// Automatic relevance compares a query's subject before any looseness in
/// question wording is considered. A competitor, a different model, or another
/// company is never allowed to stand in for the asked subject. When the query
/// has no recognizable subject the policy stays unconstrained and the existing
/// relevance rules decide.
struct ReaderAutoSearchSubject: Sendable {
    enum Relation: String, Sendable, Equatable {
        case same
        case different
        case omitted
        case ambiguous
        case unconstrained
    }

    /// Local value for one verified quote during validation.
    struct QuoteContext: Sendable, Equatable {
        let sourceIndex: Int
        let range: Range<String.Index>
        let quotedSentence: String
        let fullSentence: String
        let previousSentence: String?

        init(
            sourceIndex: Int,
            range: Range<String.Index>,
            quotedSentence: String,
            fullSentence: String,
            previousSentence: String? = nil
        ) {
            self.sourceIndex = sourceIndex
            self.range = range
            self.quotedSentence = quotedSentence
            self.fullSentence = fullSentence
            self.previousSentence = previousSentence
        }
    }

    private enum CategoryKind: Sendable, Equatable {
        case ai
        case named
    }

    private struct Spec: Sendable, Equatable {
        var modelKeys: Set<String> = []
        var brandTerms: [String] = []
        var categoryTerms: [String] = []
        var categoryKind: CategoryKind?
        var brandOnly = false
    }

    private let spec: Spec?
    private let foldedQuery: String

    var isConstrained: Bool { spec != nil }

    /// A single named product/model rather than a brand or product family.
    /// Model comparisons keep their existing metric/unit/period comparison
    /// rules instead of the brand-subject veto.
    var isModelSubject: Bool {
        guard let spec else { return false }
        return !spec.modelKeys.isEmpty
    }

    init(query: String) {
        let capped = String(query.prefix(ReaderAutoSearchIntentDetector.maxQueryCharacters))
        let cleaned = Self.comparisonText(capped, isQuery: true)
        self.foldedQuery = cleaned
        self.spec = Self.extractSpec(from: capped, cleaned: cleaned)
    }

    // MARK: - Public comparison helpers

    static func comparisonText(_ raw: String, isQuery: Bool) -> String {
        let capped = String(raw.prefix(8_000))
        var text = spacedBoundaries(fold(capped))
        text = collapseSpaces(text)
        if isQuery {
            text = strippingQuestionShell(text)
            text = trimQueryPunctuation(text)
        }
        return collapseSpaces(text)
    }

    func relation(to text: String) -> Relation {
        guard let spec else { return .unconstrained }
        let sentences = ReaderAutoSearchTextSpans.sentences(in: text)
        guard !sentences.isEmpty else { return .omitted }
        var sawSame = false
        var sawOmitted = false
        var sawAmbiguous = false
        for sentence in sentences {
            switch relationToSentence(sentence, spec: spec) {
            case .same:
                sawSame = true
            case .omitted:
                sawOmitted = true
            case .ambiguous:
                sawAmbiguous = true
            case .different:
                return .different
            case .unconstrained:
                continue
            }
        }
        if sawAmbiguous { return .ambiguous }
        if sawSame { return .same }
        if sawOmitted { return .omitted }
        return .omitted
    }

    /// Whether any sentence inside a single paragraph names the asked subject.
    /// A mixed report can mention another company in a later sentence; the
    /// quote-level check still rejects that later sentence.
    func pageContainsSubject(in text: String) -> Bool {
        guard let spec else { return true }
        for paragraph in ReaderAutoSearchTextSpans.paragraphs(in: text) {
            for sentence in ReaderAutoSearchTextSpans.sentences(in: paragraph) {
                if relationToSentence(sentence, spec: spec) == .same { return true }
            }
        }
        return false
    }

    func allowsQuote(_ context: QuoteContext, point: String) -> Bool {
        if isModelSubject {
            if relation(to: context.fullSentence) == .ambiguous { return false }
            if relation(to: point) == .ambiguous { return false }
            if relation(to: context.quotedSentence) == .ambiguous { return false }
            return true
        }
        let sentence = relation(to: context.fullSentence)
        if sentence == .unconstrained { return true }
        let claim = relation(to: point)
        guard claim == .same || claim == .omitted else { return false }
        let fragment = relation(to: context.quotedSentence)
        guard fragment == .same || fragment == .omitted else { return false }
        switch sentence {
        case .same:
            return true
        case .omitted:
            guard let previous = context.previousSentence else { return false }
            return relation(to: previous) == .same
        case .different, .ambiguous, .unconstrained:
            return false
        }
    }

    // MARK: - Extraction

    private static func extractSpec(from raw: String, cleaned: String) -> Spec? {
        guard !cleaned.isEmpty else { return nil }
        let models = ReaderAutoSearchIntentDetector.productModels(
            in: raw, limit: ReaderAutoSearchIntentDetector.maxQueryCharacters
        )
        let sideSplit = ReaderAutoSearchIntentDetector.comparisonSides(in: raw, models: models)
        if sideSplit.sides.count >= 2
            || ReaderAutoSearchIntentDetector.containsComparisonWord(raw)
            || models.count >= 2 {
            return nil
        }
        if models.count == 1, let model = models.first {
            let key = modelKey(model)
            guard !key.isEmpty else { return nil }
            return Spec(modelKeys: [key])
        }

        if let ai = extractAISubject(from: cleaned) { return ai }

        if let brand = knownBrand(in: cleaned) {
            if let category = genericCategory(in: cleaned) {
                return Spec(
                    brandTerms: brand.terms,
                    categoryTerms: [category],
                    categoryKind: .named
                )
            }
            return Spec(brandTerms: brand.terms, brandOnly: true)
        }
        return nil
    }

    private static func extractAISubject(from cleaned: String) -> Spec? {
        // Known brands first (both Chinese and English spellings).
        for brand in brandCatalog {
            for term in brand.terms where containsTerm(term, in: cleaned) {
                guard hasAIPair(brand: term, in: cleaned) else { continue }
                return Spec(
                    brandTerms: brand.terms,
                    categoryTerms: aiCategoryTerms,
                    categoryKind: .ai
                )
            }
        }
        // Generic brand + AI/Intelligence (for names outside the small table).
        let patterns: [(String, Bool)] = [
            (#"([\p{Han}]{2,8})\s*ai(?![a-z0-9])"#, true),
            (#"([\p{Han}]{2,8})\s*人工智能"#, true),
            (#"(?<![a-z0-9])([a-z][a-z0-9-]{1,20})\s+ai(?![a-z0-9])"#, false),
            (#"(?<![a-z0-9])([a-z][a-z0-9-]{1,20})\s+intelligence(?![a-z0-9])"#, false),
        ]
        for (pattern, isHan) in patterns {
            guard let regex = try? NSRegularExpression(pattern: pattern) else { continue }
            let ns = cleaned as NSString
            let range = NSRange(location: 0, length: ns.length)
            guard let match = regex.firstMatch(in: cleaned, range: range),
                  match.numberOfRanges > 1,
                  let swiftRange = Range(match.range(at: 1), in: cleaned) else { continue }
            var brand = String(cleaned[swiftRange])
                .trimmingCharacters(in: .whitespacesAndNewlines)
            if isHan {
                brand = trimHanBrand(brand)
                guard !genericBrandWords.contains(brand), brand.count >= 2 else { continue }
            } else {
                guard !genericEnglishBrandWords.contains(brand), brand.count >= 2 else { continue }
            }
            let terms = brandAliases(for: brand)
            return Spec(
                brandTerms: terms,
                categoryTerms: aiCategoryTerms,
                categoryKind: .ai
            )
        }
        return nil
    }

    private static func trimHanBrand(_ raw: String) -> String {
        var value = raw
        let prefixes = ["请问", "关于", "我想知道", "想知道", "查询", "了解", "看看", "的"]
        var changed = true
        while changed {
            changed = false
            for prefix in prefixes where value.hasPrefix(prefix) {
                value = String(value.dropFirst(prefix.count))
                changed = true
            }
        }
        for suffix in ["公司", "集团", "的"] where value.hasSuffix(suffix) && value.count > suffix.count {
            value = String(value.dropLast(suffix.count))
        }
        if value.count > 6 { return "" }
        return value
    }

    private static func knownBrand(in text: String) -> (terms: [String], canonical: String)? {
        var best: (terms: [String], canonical: String, length: Int)?
        for brand in brandCatalog {
            for term in brand.terms where containsTerm(term, in: text) {
                if best == nil || term.count > best!.length {
                    best = (brand.terms, brand.canonical, term.count)
                }
            }
        }
        return best.map { ($0.terms, $0.canonical) }
    }

    private static func brandAliases(for value: String) -> [String] {
        for brand in brandCatalog where brand.terms.contains(value) {
            return brand.terms
        }
        return [value]
    }

    private static func genericCategory(in text: String) -> String? {
        var best: String?
        for category in genericCategories where containsTerm(category, in: text) {
            if best == nil || category.count > best!.count { best = category }
        }
        return best
    }

    // MARK: - Sentence relation

    private func relationToSentence(_ rawSentence: String, spec: Spec) -> Relation {
        let sentence = Self.comparisonText(rawSentence, isQuery: false)
        guard !sentence.isEmpty else { return .omitted }

        if !spec.modelKeys.isEmpty {
            return modelRelation(sentence, keys: spec.modelKeys)
        }

        let targetRanges = Self.targetMatchRanges(in: sentence, spec: spec)
        let hasTarget = !targetRanges.isEmpty
        let competitor = Self.containsCompetitorReference(in: sentence)
        let contrast = Self.targetIsContrasted(in: sentence, targetRanges: targetRanges)
        let consumed = Self.targetConsumedByCompetitorPossessive(
            in: sentence, targetRanges: targetRanges
        )

        if hasTarget && !consumed && !contrast {
            if competitor || Self.hasOtherSubject(in: sentence, excluding: targetRanges, spec: spec) {
                return .ambiguous
            }
            return .same
        }
        if hasTarget && (consumed || contrast) {
            if !Self.hasTargetOutsidePossessive(in: sentence, targetRanges: targetRanges) {
                return .different
            }
        }
        if competitor { return .different }
        if Self.hasOtherSubject(in: sentence, excluding: [], spec: spec) { return .different }
        if spec.brandTerms.contains(where: { Self.containsTerm($0, in: sentence) }) {
            return .different
        }
        return .omitted
    }

    private func modelRelation(_ sentence: String, keys: Set<String>) -> Relation {
        let found = ReaderAutoSearchIntentDetector.productModels(in: sentence, limit: 600)
        let foundKeys = Set(found.map(Self.modelKey).filter { !$0.isEmpty })
        let hasTarget = !foundKeys.isDisjoint(with: keys)
        if hasTarget {
            if Self.containsCompetitorReference(in: sentence) { return .ambiguous }
            // Another model may appear in the same comparison sentence; the
            // existing metric/unit/period checks decide whether that claim is
            // supported, while an explicit competitor reference stays vetoed.
            return .same
        }
        if !foundKeys.isEmpty { return .different }
        if found.isEmpty {
            let queryLetters = keys.compactMap { key -> String? in
                let letters = key.filter(\.isLetter)
                return letters.count >= 2 ? letters : nil
            }
            if queryLetters.contains(where: { sentence.contains($0) }) {
                return .different
            }
        }
        if Self.containsCompetitorReference(in: sentence) { return .different }
        if Self.containsAnyKnownBrand(in: sentence) { return .different }
        return .omitted
    }

    private static func targetMatchRanges(in sentence: String, spec: Spec) -> [Range<String.Index>] {
        if spec.categoryKind == .ai {
            var ranges: [Range<String.Index>] = []
            for brand in spec.brandTerms {
                for category in spec.categoryTerms {
                    ranges.append(contentsOf: aiPairRanges(brand: brand, category: category, in: sentence))
                }
            }
            return mergedRanges(ranges)
        }
        if spec.brandOnly {
            var ranges: [Range<String.Index>] = []
            for brand in spec.brandTerms {
                ranges.append(contentsOf: termRanges(brand, in: sentence))
            }
            return mergedRanges(ranges)
        }
        // Named brand + category: both must be present in the sentence.
        guard let category = spec.categoryTerms.first,
              containsAnyTerm(spec.brandTerms, in: sentence),
              containsTerm(category, in: sentence) else { return [] }
        var ranges: [Range<String.Index>] = []
        for brand in spec.brandTerms {
            ranges.append(contentsOf: termRanges(brand, in: sentence))
        }
        ranges.append(contentsOf: termRanges(category, in: sentence))
        return mergedRanges(ranges)
    }

    private static func aiPairRanges(brand: String, category: String, in text: String) -> [Range<String.Index>] {
        let brandIsHan = brand.unicodeScalars.contains(where: { isHan($0) })
        let escapedBrand = NSRegularExpression.escapedPattern(for: brand)
        let escapedCategory = NSRegularExpression.escapedPattern(for: category)
        let categoryIsLatin = category.unicodeScalars.contains(where: { isASCIILetter($0) })
        let categoryTail = categoryIsLatin ? "(?![a-z0-9])" : ""
        let gap = brandIsHan ? #"\s*"# : #"\s+"#
        let brandHead = brandIsHan ? "" : "(?<![a-z0-9])"
        let pattern = brandHead + escapedBrand + gap + escapedCategory + categoryTail
        guard let regex = try? NSRegularExpression(pattern: pattern) else { return [] }
        let ns = text as NSString
        let matches = regex.matches(in: text, range: NSRange(location: 0, length: ns.length))
        return matches.compactMap { Range($0.range, in: text) }
    }

    private static func termRanges(_ term: String, in text: String) -> [Range<String.Index>] {
        if term.unicodeScalars.allSatisfy({ !isASCIILetter($0) }) {
            var result: [Range<String.Index>] = []
            var search = text.startIndex
            while search < text.endIndex, let range = text.range(of: term, range: search..<text.endIndex) {
                result.append(range)
                search = range.upperBound
            }
            return result
        }
        let escaped = NSRegularExpression.escapedPattern(for: term)
        let pattern = "(?<![a-z0-9])\(escaped)(?![a-z0-9])"
        guard let regex = try? NSRegularExpression(pattern: pattern) else { return [] }
        let ns = text as NSString
        return regex.matches(in: text, range: NSRange(location: 0, length: ns.length)).compactMap {
            Range($0.range, in: text)
        }
    }

    private static func hasAIPair(brand: String, in text: String) -> Bool {
        aiCategoryTerms.contains { !aiPairRanges(brand: brand, category: $0, in: text).isEmpty }
    }

    private static func containsAnyKnownBrand(in text: String) -> Bool {
        brandCatalog.contains { brand in
            brand.terms.contains { containsTerm($0, in: text) }
        }
    }

    private static func containsCompetitorReference(in text: String) -> Bool {
        competitorPhrases.contains { containsTerm($0, in: text) }
    }

    private static func targetIsContrasted(
        in sentence: String, targetRanges: [Range<String.Index>]
    ) -> Bool {
        guard !targetRanges.isEmpty else { return false }
        let markers = ["而不是", "而非", "并非", "不是", "rather than", "instead of"]
        for marker in markers {
            for markerRange in termRangesContainingPhrase(marker, in: sentence) {
                for target in targetRanges where target.lowerBound >= markerRange.upperBound {
                    let gap = sentence[markerRange.upperBound..<target.lowerBound]
                    if gap.trimmingCharacters(in: .whitespacesAndNewlines).count <= 2 {
                        return true
                    }
                }
            }
        }
        return false
    }

    private static func termRangesContainingPhrase(
        _ phrase: String, in sentence: String
    ) -> [Range<String.Index>] {
        var result: [Range<String.Index>] = []
        var search = sentence.startIndex
        while search < sentence.endIndex,
              let range = sentence.range(of: phrase, range: search..<sentence.endIndex) {
            result.append(range)
            search = range.upperBound
        }
        return result
    }

    private static func targetConsumedByCompetitorPossessive(
        in sentence: String, targetRanges: [Range<String.Index>]
    ) -> Bool {
        guard !targetRanges.isEmpty else { return false }
        let tails = ["的竞品", "竞品", "的竞争对手", "竞争对手", "的对手", "对手", "的竞争者", "竞争者"]
        for target in targetRanges {
            let after = sentence[target.upperBound...]
                .trimmingCharacters(in: .whitespacesAndNewlines)
            for tail in tails where after.hasPrefix(tail) {
                return true
            }
            if after.hasPrefix("'s competitor") || after.hasPrefix("'s rival")
                || after.hasPrefix(" competitor") || after.hasPrefix(" rival") {
                return true
            }
        }
        return false
    }

    private static func hasTargetOutsidePossessive(
        in sentence: String, targetRanges: [Range<String.Index>]
    ) -> Bool {
        let tails = ["的竞品", "竞品", "的竞争对手", "竞争对手", "的对手", "对手", "的竞争者", "竞争者"]
        for target in targetRanges {
            let after = sentence[target.upperBound...]
                .trimmingCharacters(in: .whitespacesAndNewlines)
            let consumed = tails.contains { after.hasPrefix($0) }
                || after.hasPrefix("'s competitor") || after.hasPrefix("'s rival")
                || after.hasPrefix(" competitor") || after.hasPrefix(" rival")
            if !consumed { return true }
        }
        return false
    }

    private static func hasOtherSubject(
        in sentence: String, excluding targetRanges: [Range<String.Index>], spec: Spec
    ) -> Bool {
        // Another known brand appearing in the same sentence.
        for brand in brandCatalog {
            for term in brand.terms {
                let ranges = termRanges(term, in: sentence)
                if ranges.contains(where: { !overlaps($0, targetRanges) && !overlaps($0, specRanges(of: spec, in: sentence)) }) {
                    return true
                }
            }
        }
        // Generic brand + AI patterns.
        if spec.categoryKind == .ai {
            let patterns = [
                #"(?<![a-z0-9])([a-z][a-z0-9-]{1,20})\s+(?:ai|intelligence)(?![a-z0-9])"#,
                #"([\p{Han}]{2,6})\s*(?:ai|人工智能)(?![a-z0-9])"#,
            ]
            for pattern in patterns {
                guard let regex = try? NSRegularExpression(pattern: pattern) else { continue }
                let ns = sentence as NSString
                let matches = regex.matches(in: sentence, range: NSRange(location: 0, length: ns.length))
                for match in matches {
                    guard let full = Range(match.range, in: sentence),
                          let first = Range(match.range(at: 1), in: sentence) else { continue }
                    if overlaps(full, targetRanges) { continue }
                    let prefix = String(sentence[first]).trimmingCharacters(in: .whitespacesAndNewlines)
                    if genericBrandWords.contains(prefix) || genericEnglishBrandWords.contains(prefix) {
                        continue
                    }
                    return true
                }
            }
        }
        return false
    }

    private static func specRanges(of spec: Spec, in sentence: String) -> [Range<String.Index>] {
        var ranges: [Range<String.Index>] = []
        for term in spec.brandTerms { ranges.append(contentsOf: termRanges(term, in: sentence)) }
        for term in spec.categoryTerms { ranges.append(contentsOf: termRanges(term, in: sentence)) }
        return ranges
    }

    private static func overlaps(_ lhs: Range<String.Index>, _ rhs: [Range<String.Index>]) -> Bool {
        rhs.contains { lhs.lowerBound < $0.upperBound && $0.lowerBound < lhs.upperBound }
    }

    private static func mergedRanges(_ ranges: [Range<String.Index>]) -> [Range<String.Index>] {
        let sorted = ranges.sorted { $0.lowerBound < $1.lowerBound }
        var result: [Range<String.Index>] = []
        for range in sorted {
            if let last = result.last, range.lowerBound <= last.upperBound {
                result[result.count - 1] = last.lowerBound..<max(last.upperBound, range.upperBound)
            } else {
                result.append(range)
            }
        }
        return result
    }

    // MARK: - Matching primitives

    static func fold(_ raw: String) -> String {
        let folded = raw.folding(
            options: [.widthInsensitive, .caseInsensitive],
            locale: Locale(identifier: "en_US_POSIX")
        )
        guard folded.unicodeScalars.contains(where: isHan) else { return folded }
        return folded.applyingTransform(traditionalToSimplified, reverse: false) ?? folded
    }

    private static func spacedBoundaries(_ folded: String) -> String {
        var output = ""
        output.reserveCapacity(folded.count)
        for character in folded {
            if let scalar = character.unicodeScalars.first,
               character.unicodeScalars.count == 1,
               boundarySeparators.contains(scalar) {
                output.append(" ")
            } else {
                output.append(character)
            }
        }
        return output
    }

    private static func collapseSpaces(_ text: String) -> String {
        text.split(whereSeparator: { $0.isWhitespace }).joined(separator: " ")
    }

    private static func strippingQuestionShell(_ text: String) -> String {
        var value = text.trimmingCharacters(in: .whitespacesAndNewlines)
        value = value.replacingOccurrences(
            of: #"^(?:请问\s*)+"#, with: "", options: .regularExpression
        )
        let tail = #"(?:[\s,，、。.!！?？]*(?:有哪些|有什么)\s*(?:新进展|新变化|新情况|变化|进展)?)+[\s,，、。.!！?？]*$"#
        let stripped = value.replacingOccurrences(of: tail, with: "", options: .regularExpression)
            .trimmingCharacters(in: .whitespacesAndNewlines)
        if hasComparableContent(stripped) {
            value = stripped
        }
        return value
    }

    private static func trimQueryPunctuation(_ text: String) -> String {
        var value = text.trimmingCharacters(in: .whitespacesAndNewlines)
        let trailing = CharacterSet(charactersIn: "?？!！。.")
            .union(.whitespacesAndNewlines)
        while let last = value.last, last.unicodeScalars.allSatisfy({
            trailing.contains($0) || $0.value == 0x3002
        }) {
            value.removeLast()
        }
        return value
    }

    private static func hasComparableContent(_ text: String) -> Bool {
        text.unicodeScalars.contains { scalar in
            scalar.properties.isAlphabetic || CharacterSet.decimalDigits.contains(scalar) || isHan(scalar)
        }
    }

    private static func containsTerm(_ term: String, in text: String) -> Bool {
        !termRanges(term, in: text).isEmpty
    }

    private static func containsAnyTerm(_ terms: [String], in text: String) -> Bool {
        terms.contains { containsTerm($0, in: text) }
    }

    private static func modelKey(_ model: String) -> String {
        model.lowercased().filter { $0.isLetter || $0.isNumber }
    }

    private static func isHan(_ scalar: Unicode.Scalar) -> Bool {
        switch scalar.value {
        case 0x3040...0x30FF,
             0x3400...0x4DBF,
             0x4E00...0x9FFF,
             0xF900...0xFAFF,
             0xAC00...0xD7AF:
            return true
        default:
            return false
        }
    }

    private static func isASCIILetter(_ scalar: Unicode.Scalar) -> Bool {
        (65...90).contains(scalar.value) || (97...122).contains(scalar.value)
    }

    // MARK: - Vocabulary

    private static let traditionalToSimplified = StringTransform(rawValue: "Traditional-Simplified")

    private static let boundarySeparators: Set<Unicode.Scalar> = {
        let characters = "()（）[]【】「」『』《》〈〉<>“”\"'’‘,，、;；:：|·"
        return Set(characters.unicodeScalars)
    }()

    private static let aiCategoryTerms = ["ai", "人工智能", "intelligence"]

    private static let genericCategories: [String] = [
        "发布会", "操作系统", "手机壳", "智能手表", "新能源车", "机器人",
        "笔记本", "芯片", "手机", "汽车", "电车", "电池", "电脑", "平板",
        "手表", "耳机", "电视", "相机", "系统", "游戏", "模型", "眼镜",
        "音箱", "服务", "财报", "股价", "业绩", "云",
    ]

    private static let brandCatalog: [(canonical: String, terms: [String])] = [
        ("苹果", ["苹果", "apple"]),
        ("三星", ["三星", "samsung"]),
        ("华为", ["华为", "huawei"]),
        ("小米", ["小米", "xiaomi"]),
        ("微软", ["微软", "microsoft"]),
        ("谷歌", ["谷歌", "google", "alphabet"]),
        ("亚马逊", ["亚马逊", "amazon"]),
        ("特斯拉", ["特斯拉", "tesla"]),
        ("英伟达", ["英伟达", "nvidia"]),
        ("英特尔", ["英特尔", "intel"]),
        ("高通", ["高通", "qualcomm"]),
        ("索尼", ["索尼", "sony"]),
        ("任天堂", ["任天堂", "nintendo"]),
        ("Meta", ["meta", "脸书", "facebook"]),
        ("OpenAI", ["openai"]),
        ("字节跳动", ["字节跳动", "bytedance"]),
        ("腾讯", ["腾讯", "tencent"]),
        ("阿里巴巴", ["阿里巴巴", "阿里", "alibaba"]),
        ("百度", ["百度", "baidu"]),
        ("比亚迪", ["比亚迪", "byd"]),
        ("联想", ["联想", "lenovo"]),
        ("戴尔", ["戴尔", "dell"]),
        ("惠普", ["惠普", "hewlett-packard"]),
        ("荣耀", ["荣耀", "honor"]),
        ("OPPO", ["oppo"]),
        ("vivo", ["vivo"]),
        ("一加", ["一加", "oneplus"]),
        ("蔚来", ["蔚来", "nio"]),
        ("小鹏", ["小鹏", "xpeng"]),
    ]

    private static let genericBrandWords: Set<String> = [
        "其他厂商", "其它厂商", "另一家厂商", "另一厂商", "其他公司", "其它公司",
        "另一家公司", "这家的", "这家公司", "该公司", "某公司", "某厂商",
        "生成式", "语音", "多语言", "人工智能", "机器", "边缘", "端侧", "云端",
        "其他", "另一家", "多家", "一家", "这家", "产品", "功能", "技术",
        "模型", "系统", "芯片", "手机", "电脑", "行业", "市场", "企业", "公司",
        "厂商", "领域", "方面", "平台", "应用", "全新", "新款", "智能",
    ]

    private static let genericEnglishBrandWords: Set<String> = [
        "the", "a", "an", "new", "this", "that", "other", "another", "generative",
        "artificial", "general", "some", "many", "most", "such", "its", "their",
        "company", "firm", "vendor", "maker", "product", "model", "system",
    ]

    private static let competitorPhrases: [String] = [
        "其他厂商", "其它厂商", "另一家厂商", "另一厂商", "另一家公司", "其他公司",
        "其它公司", "另一家", "其他品牌", "其它品牌", "竞争对手", "竞争者",
        "竞品", "友商", "对手", "other vendors", "other companies", "another company",
        "another manufacturer", "another vendor", "another firm", "competitor",
        "competitors", "rival", "rivals",
    ]
}

typealias QuoteContext = ReaderAutoSearchSubject.QuoteContext

/// Shared paragraph and sentence spans used by both subject matching and quote
/// context extraction. Indices always point into the original string.
enum ReaderAutoSearchTextSpans {
    struct SentenceSpan {
        let range: Range<String.Index>
        let text: String
        let paragraphIndex: Int
        let endsWithTerminator: Bool
    }

    static func paragraphs(in text: String) -> [String] {
        paragraphsAndRanges(in: text).map { String(text[$0]) }
    }

    static func sentences(in text: String) -> [String] {
        sentenceSpans(in: text).map(\.text)
    }

    static func sentenceSpans(in text: String) -> [SentenceSpan] {
        let paragraphRanges = paragraphsAndRanges(in: text)
        var spans: [SentenceSpan] = []
        var paragraphIndex = 0
        for paragraph in paragraphRanges {
            spans.append(contentsOf: sentenceSpans(in: text, range: paragraph, paragraphIndex: paragraphIndex))
            paragraphIndex += 1
        }
        return spans.filter { !$0.text.isEmpty }
    }

    static func paragraphsAndRanges(in text: String) -> [Range<String.Index>] {
        var result: [Range<String.Index>] = []
        var paragraphStart = text.startIndex
        var index = text.startIndex
        while index < text.endIndex {
            let current = text[index]
            if current.unicodeScalars.count == 1,
               current.unicodeScalars.first?.value == 0x2029 {
                if paragraphStart < index { result.append(paragraphStart..<index) }
                index = text.index(after: index)
                paragraphStart = index
                continue
            }
            if isLineBreak(current) {
                var lookahead = text.index(after: index)
                var blank = false
                while lookahead < text.endIndex {
                    let next = text[lookahead]
                    if isLineBreak(next) {
                        blank = true
                        break
                    }
                    if next == " " || next == "\t" {
                        lookahead = text.index(after: lookahead)
                        continue
                    }
                    break
                }
                if blank, paragraphStart < index {
                    result.append(paragraphStart..<index)
                    if lookahead < text.endIndex {
                        index = text.index(after: lookahead)
                    }
                    paragraphStart = index
                    continue
                }
            }
            index = text.index(after: index)
        }
        if paragraphStart < text.endIndex { result.append(paragraphStart..<text.endIndex) }
        return result
    }

    private static func sentenceSpans(
        in text: String, range: Range<String.Index>, paragraphIndex: Int
    ) -> [SentenceSpan] {
        var spans: [SentenceSpan] = []
        var start: String.Index?
        var index = range.lowerBound
        while index < range.upperBound {
            let current = text[index]
            let next = text.index(after: index)
            let breakBefore = isLineBreak(current)
            if breakBefore {
                if let existing = start {
                    appendSpan(
                        text: text, start: existing, end: index, terminated: true,
                        paragraphIndex: paragraphIndex, to: &spans
                    )
                    start = nil
                }
                index = next
                continue
            }
            if start == nil, !isWhitespace(current) {
                start = index
            }
            let terminated = isSentenceTerminator(current, in: text, at: index)
            if terminated {
                if let existing = start {
                    appendSpan(
                        text: text, start: existing, end: next, terminated: true,
                        paragraphIndex: paragraphIndex, to: &spans
                    )
                    start = nil
                }
            }
            index = next
        }
        if let existing = start {
            appendSpan(
                text: text, start: existing, end: range.upperBound, terminated: false,
                paragraphIndex: paragraphIndex, to: &spans
            )
        }
        return spans
    }

    private static func appendSpan(
        text: String,
        start: String.Index,
        end: String.Index,
        terminated: Bool,
        paragraphIndex: Int,
        to spans: inout [SentenceSpan]
    ) {
        var lower = start
        var upper = end
        while lower < upper, isWhitespace(text[lower]) {
            lower = text.index(after: lower)
        }
        while lower < upper {
            let before = text.index(before: upper)
            if isWhitespace(text[before]) {
                upper = before
            } else {
                break
            }
        }
        guard lower < upper else { return }
        let value = String(text[lower..<upper])
        guard !value.isEmpty else { return }
        spans.append(SentenceSpan(
            range: lower..<upper,
            text: value,
            paragraphIndex: paragraphIndex,
            endsWithTerminator: terminated
        ))
    }

    private static func isSentenceTerminator(
        _ character: Character, in text: String, at index: String.Index
    ) -> Bool {
        if "。！？!?；;".contains(character) { return true }
        if character == "." {
            let next = text.index(after: index)
            if next < text.endIndex, text[next].isNumber { return false }
            return true
        }
        return false
    }

    private static func isLineBreak(_ character: Character) -> Bool {
        character.isNewline
    }

    private static func isWhitespace(_ character: Character) -> Bool {
        character.isWhitespace
    }
}
