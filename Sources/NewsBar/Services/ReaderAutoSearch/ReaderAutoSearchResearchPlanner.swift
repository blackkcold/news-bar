import Foundation

/// Deterministic query outline for the lightweight research summary.
///
/// The first retrieval query stays the reader's own wording. One expansion
/// query is planned up front so the first model turn already has material for
/// an explanation and an addition. One follow-up slot is kept in reserve for a
/// model-requested second-round search; it is never consumed automatically.
enum ReaderAutoSearchResearchPlanner {
    static let maxQueryCharacters = 200

    static func plan(
        base: EvidenceQueryPlan,
        question: String,
        intent: ReaderAutoSearchIntent,
        language: AppLanguage,
        maxQueries: Int
    ) -> EvidenceQueryPlan {
        let cap = max(0, min(maxQueries, 3))
        var queries = Array(base.queries.prefix(cap))
        let trimmed = question.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty, cap > 0 else {
            return EvidenceQueryPlan(queries: queries, recency: intent.recency)
        }

        func key(_ text: String) -> String {
            text
                .folding(options: [.widthInsensitive, .caseInsensitive], locale: Locale(identifier: "en_US_POSIX"))
                .split(whereSeparator: \.isWhitespace)
                .joined()
                .lowercased()
        }

        func makeQuery(_ role: EvidenceQuery.Role, suffix: String) -> EvidenceQuery? {
            let raw = suffix.isEmpty ? trimmed : trimmed + " " + suffix
            let text = String(raw.prefix(maxQueryCharacters))
                .trimmingCharacters(in: .whitespacesAndNewlines)
            let identity = key(text)
            guard !identity.isEmpty else { return nil }
            return EvidenceQuery(text: text, recency: intent.recency, role: role)
        }

        // The planned expansion runs directly after the reader's wording so a
        // typical single-query topic retrieves explain + extension material in
        // the first pass. Derived base variants stay eligible for later slots.
        if cap >= 2,
           let expansion = makeQuery(.expansion, suffix: expansionSuffix(intent.kind, language: language)),
           !queries.contains(where: { key($0.text) == key(expansion.text) }) {
            let insertion = min(1, queries.count)
            queries.insert(expansion, at: insertion)
            queries = Array(queries.prefix(cap))
        }
        if queries.count < cap,
           let followup = makeQuery(.followup, suffix: followupSuffix(language)),
           !queries.contains(where: { key($0.text) == key(followup.text) }) {
            queries.append(followup)
        }
        return EvidenceQueryPlan(queries: queries, recency: intent.recency)
    }

    private static func expansionSuffix(_ kind: AnswerKind, language: AppLanguage) -> String {
        if language == .en {
            switch kind {
            case .term: return "applications risks explained"
            case .event: return "cause impact timeline"
            case .number: return "data source basis"
            case .comparison: return "comparison data"
            case .howto: return "steps conditions limitations"
            }
        }
        switch kind {
        case .term: return "应用 影响 风险"
        case .event: return "原因 影响 进展"
        case .number: return "数据 来源 口径"
        case .comparison: return "对比 数据"
        case .howto: return "步骤 条件 限制"
        }
    }

    private static func followupSuffix(_ language: AppLanguage) -> String {
        language == .en ? "latest analysis details" : "最新 进展 分析"
    }
}
