import Foundation

/// Adapts the shared search router for user-initiated web searches.
/// The router stays alive for the gateway's lifetime so cache and cooldown
/// state can be reused between searches.
///
/// The production gateway uses `ResearchServiceAssembly.shared.searchRouter`:
/// one router, one `SearchQuotaStore`, one search ledger for manual search, AI
/// search and research. Each `search` call creates exactly one
/// `SearchAttemptTicket(limit: 6)`; a cached or skipped provider does not
/// consume it.
struct ManualSearchGateway: Sendable {
    private let router: SearchRouter

    init(router: SearchRouter = ResearchServiceAssembly.shared.searchRouter) {
        self.router = router
    }

    func search(
        text: String,
        language: AppLanguage,
        enabledProviders: Set<SearchProviderID>,
        keys: [SearchProviderID: String],
        recency: SearchRecency = .month
    ) async throws -> SearchBatch {
        let sanitizedText = SecurityPolicies.sanitizeUserInput(text)
        guard !sanitizedText.isEmpty else {
            throw SearchUnavailableError(failures: [
                SearchProviderFailure(provider: nil, reason: .emptyQuery),
            ])
        }
        // Eight results and six attempts are the manual-search contract. A
        // widened recency window changes the query text/window only.
        let query = SearchQuery(
            text: sanitizedText,
            recency: recency,
            language: language.bcp47,
            maxResults: 8
        )
        let configuration = SearchRouterConfiguration(
            enabled: enabledProviders,
            keys: keys
        )

        // One user action is one dispatch budget. Widening the recency window
        // changes the query, never the number of attempts: a "past year"
        // search still uses the same six-slot ticket and three-provider cap.
        return try await router.search(
            query,
            configuration: configuration,
            maxAttempts: 6,
            maxProviderAttempts: 3,
            useCache: true,
            ticket: SearchAttemptTicket(limit: 6)
        )
    }
}
