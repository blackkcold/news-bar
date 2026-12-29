import Foundation

/// Resolves the summary credential for one session. The production value reads
/// `AppSettings`; tests inject a fake so no key vault is touched.
typealias ReaderAutoSearchKeyResolver = @MainActor (AIKeyContext) async throws -> ProviderBoundKey

/// Builds the metered summary client. The production value is the only place
/// that turns a resolved key into an HTTP client.
typealias ReaderAutoSearchSummaryClientFactory = @MainActor (
    ResolvedAIConnection,
    String,
    String
) -> any AIChatClienting

/// Test seam for the strict, pre-reserved automatic model path.
typealias ReaderAutoSearchStrictClientFactory = @MainActor (
    ResolvedAIConnection,
    String,
    String,
    AIChatQuota,
    @escaping @Sendable () async throws -> Void
) -> any AIChatClienting

/// One strict, pre-reserved automatic summary run.
///
/// Each `complete` performs at most one transport attempt and never retries.
/// A legal tool path reserves two dispatches atomically up front; the unused
/// slot is released with `releaseUnusedDispatches` when the first turn does not
/// need it. Dispatched attempts always settle through the shared quota store,
/// even when their outcome or cost is unknown.
@MainActor
final class ReaderAutoSearchStrictSummaryRun {
    let price: ModelPrice?
    /// True only when two dispatches were atomically reserved and the model
    /// has a known price. Callers must not offer tools when this is false.
    let toolPathEnabled: Bool
    let reservedDispatches: Int

    private let client: any AIChatClienting
    private let pool: AIChatPreReservedQuotaPool
    private var lastDispatchCostKnown = false

    init(
        client: any AIChatClienting,
        pool: AIChatPreReservedQuotaPool,
        price: ModelPrice?,
        toolPathEnabled: Bool,
        reservedDispatches: Int
    ) {
        self.client = client
        self.pool = pool
        self.price = price
        self.toolPathEnabled = toolPathEnabled
        self.reservedDispatches = reservedDispatches
    }

    var remainingDispatches: Int { pool.remainingCount }
    /// Actual transport attempts entered, including failed or timed-out ones.
    var dispatchCount: Int { pool.dispatchedCount }
    var lastCostKnown: Bool { lastDispatchCostKnown }

    func complete(
        _ request: AIChatRequest,
        redeem: (@Sendable () throws -> Void)? = nil
    ) async throws -> AIChatResponse {
        if Task.isCancelled {
            _ = pool.releaseRemaining()
            throw CancellationError()
        }
        // A second turn after a dispatched attempt with unknown cost must not
        // buy another request; this covers tool follow-ups and repairs alike.
        if pool.dispatchedCount > 0 && !lastDispatchCostKnown {
            _ = pool.releaseRemaining()
            throw AISearchError.quotaUnavailable
        }
        let before = pool.dispatchedCount
        do {
            let response = try await client.complete(request, redeem: redeem)
            if pool.dispatchedCount > before {
                lastDispatchCostKnown = response.usage != nil
            }
            return response
        } catch {
            if pool.dispatchedCount > before {
                lastDispatchCostKnown = false
            }
            // The run is stopping on this error; slots that were never
            // dispatched must not stay reserved.
            _ = pool.releaseRemaining()
            throw error
        }
    }

    /// The only sanctioned second dispatch for a legal tool turn. Unknown
    /// pricing or missing usage on the first turn keeps the slot unused and
    /// fails closed instead of buying another request.
    func completeToolFollowUp(
        _ request: AIChatRequest,
        after firstResponse: AIChatResponse,
        redeem: (@Sendable () throws -> Void)? = nil
    ) async throws -> AIChatResponse {
        guard toolPathEnabled,
              pool.remainingCount > 0,
              pool.dispatchedCount == 1,
              firstResponse.usage != nil,
              lastDispatchCostKnown else {
            _ = pool.releaseRemaining()
            throw AISearchError.quotaUnavailable
        }
        return try await complete(request, redeem: redeem)
    }

    /// Releases every slot that was never dispatched. Safe to call after a
    /// successful first turn, a parse failure, or cancellation before dispatch.
    @discardableResult
    func releaseUnusedDispatches() -> Int {
        pool.releaseRemaining()
    }
}

/// Production graph for one side-window session.
///
/// It owns all settings and credential access, so `ReaderAutoSearchService`
/// stays free of stores and the UI never builds a router or a page reader.
///
/// Rules kept here:
/// - search and page reads share one per-execution `SearchRunScope` with the
///   `.runOnly` cache policy: no persistent read, write or cross-session merge;
/// - reads use `ReaderAutoSearchStrictFetcher.live(runScope:)`, which is at
///   most one HTTP request per read;
/// - the summary client is metered, sends no thinking field and disables any
///   hidden retry, so one service call is one dispatch;
/// - the API key is resolved lazily, only after the grant, privacy and network
///   checks, and never for the automatic search providers.
///
/// Cold-key identity:
/// A first run often has no in-memory key. Reading it from the encrypted store
/// and activating it rolls `modelCatalogRevision` once, because `cachedAPIKey`
/// invalidates the model catalog by design. That roll is not a provider,
/// account, endpoint, model or credential change: it is the one verifiable
/// activation transition for this session. It is accepted only when
/// - provider, account and custom endpoint identity are unchanged,
/// - the current cached key is exactly the key that was just bound,
/// - the settings still report the activated context as current, and
/// - it happens at most once per runtime.
///
/// Any later revision change, a different key, or a real provider/model/endpoint
/// change stops the summary. The key value is never logged or compared outside
/// this process.
@MainActor
final class ReaderAutoSearchRuntime: @unchecked Sendable {
    /// Secret-free configuration identity for session invalidation checks.
    /// It never includes a key value and performs no vault or cache read.
    struct ConfigurationIdentity: Sendable, Equatable {
        let providerID: String
        let account: String
        let endpointIdentity: String?
        let effectiveModel: String
        let aiSearchEnabled: Bool
        let aiSearchUseWeb: Bool
        let hasUsableProviderSelection: Bool
        let credentialIntentRevision: UUID
    }

    /// Pure settings snapshot for the input hint and `makeService`. Never
    /// constructs a runtime, reads a key or touches a cache.
    @MainActor
    static func summaryBlock(for settings: AppSettings) -> ReaderAutoSearchReason? {
        guard settings.aiSearchEnabled else { return .aiDisabled }
        guard settings.aiSearchUseWeb else { return .webSummaryDisabled }
        guard settings.hasUsableProviderSelection else { return .missingProvider }
        guard !settings.effectiveAISearchModel.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
        else { return .missingModel }
        return nil
    }

    /// Secret-free, read-only identity compared in memory by the session.
    /// `modelCatalogRevision` is deliberately excluded: it rolls on catalog
    /// refresh and cold key activation without changing the account.
    @MainActor
    static func configurationIdentity(for settings: AppSettings) -> ConfigurationIdentity {
        let keyContext = settings.aiKeyContext
        return ConfigurationIdentity(
            providerID: keyContext.providerID,
            account: keyContext.account,
            endpointIdentity: keyContext.endpointIdentity,
            effectiveModel: settings.effectiveAISearchModel
                .trimmingCharacters(in: .whitespacesAndNewlines),
            aiSearchEnabled: settings.aiSearchEnabled,
            aiSearchUseWeb: settings.aiSearchUseWeb,
            hasUsableProviderSelection: settings.hasUsableProviderSelection,
            credentialIntentRevision: settings.aiCredentialIntentRevision
        )
    }

    let settings: AppSettings
    let isPrivateContext: Bool
    private let authorizationCenter: ReaderAutoSearchAuthorizationCenter
    /// Credential context this session is allowed to use. It starts as the
    /// context captured at submit and moves forward only through the verified
    /// activation above.
    private var acceptedKeyContext: AIKeyContext
    /// Key bound to `acceptedKeyContext`, when one has been read or was already
    /// cached. `nil` means no key has been bound yet in this session.
    private var acceptedKey: String?
    /// True after the single cold-activation transition was accepted.
    private var didAcceptActivation = false
    /// Model captured when the run starts. A model change is a real
    /// configuration change and invalidates the summary.
    private let boundModel: String
    /// Secret-free configuration captured when the session starts.
    private let boundConfigurationIdentity: ConfigurationIdentity
    /// False when the app cannot produce a summary at all. The web list is
    /// unaffected; only page fetching and the model slot are skipped.
    let summaryPossible: Bool
    /// Original reason for `summaryPossible == false`, forwarded to the
    /// service so diagnostics never have to infer it.
    let summaryBlockReason: ReaderAutoSearchReason?

    private let quotaStore: AIQuotaStore
    private let resolveKey: ReaderAutoSearchKeyResolver
    private let makeSummaryClient: ReaderAutoSearchSummaryClientFactory
    private let makeStrictSummaryClient: ReaderAutoSearchStrictClientFactory?
    private let usesProductionSummaryClient: Bool

    convenience init(
        settings: AppSettings,
        isPrivateContext: Bool,
        authorizationCenter: ReaderAutoSearchAuthorizationCenter? = nil
    ) {
        self.init(
            settings: settings,
            isPrivateContext: isPrivateContext,
            authorizationCenter: authorizationCenter,
            resolveKey: { expected in
                try await settings.resolveBoundAPIKey(expected: expected)
            },
            makeSummaryClient: { connection, key, model in
                let price = connection.customPrice
                    ?? AIPriceCatalog.price(for: connection.providerID, model: model)
                return AIChatClientFactory.metered(
                    origin: .aiSearch,
                    policy: settings.aiQuotaPolicy,
                    price: price,
                    connection: connection,
                    apiKey: key,
                    model: model,
                    // `.providerDefault` sends no thinking field, so a 400/422
                    // cannot buy a second "without thinking" dispatch behind
                    // the service's back.
                    thinking: .providerDefault,
                    timeout: 15,
                    allowsHiddenRetry: false
                )
            },
            makeStrictSummaryClient: nil,
            quotaStore: ResearchServiceAssembly.shared.aiQuota,
            usesProductionSummaryClient: true
        )
    }

    init(
        settings: AppSettings,
        isPrivateContext: Bool,
        authorizationCenter: ReaderAutoSearchAuthorizationCenter? = nil,
        resolveKey: @escaping ReaderAutoSearchKeyResolver,
        makeSummaryClient: @escaping ReaderAutoSearchSummaryClientFactory,
        makeStrictSummaryClient: ReaderAutoSearchStrictClientFactory? = nil,
        quotaStore: AIQuotaStore = ResearchServiceAssembly.shared.aiQuota,
        usesProductionSummaryClient: Bool = false
    ) {
        self.settings = settings
        self.isPrivateContext = isPrivateContext
        self.authorizationCenter = authorizationCenter ?? .shared
        self.acceptedKeyContext = settings.aiKeyContext
        let cached = settings.usableCachedAPIKey ?? ""
        self.acceptedKey = cached.isEmpty ? nil : cached
        self.boundModel = settings.effectiveAISearchModel
            .trimmingCharacters(in: .whitespacesAndNewlines)
        let block = Self.summaryBlock(for: settings)
        self.summaryBlockReason = block
        self.summaryPossible = block == nil
        self.boundConfigurationIdentity = Self.configurationIdentity(for: settings)
        self.quotaStore = quotaStore
        self.resolveKey = resolveKey
        self.makeSummaryClient = makeSummaryClient
        self.makeStrictSummaryClient = makeStrictSummaryClient
        self.usesProductionSummaryClient = usesProductionSummaryClient
        self.authorizationCenter.track(settings: settings)
    }

    func authorization() -> ReaderAutoSearchAuthorization {
        authorizationCenter.authorization(
            settings: settings,
            extraPrivate: isPrivateContext
        )
    }

    func canDispatchSummary() -> Bool {
        guard summaryPossible, Self.summaryBlock(for: settings) == nil else { return false }
        return ReaderAutoSearchQuotaGate(
            policy: settings.aiQuotaPolicy,
            store: quotaStore
        ).canDispatch()
    }

    /// One summary call. Every guard runs before any credential read, so an
    /// unauthorized, private or offline session cannot touch the key vault.
    /// `redeem` is the caller's one-shot permit, invoked at the real transport
    /// boundary after final authorization/cancellation checks.
    func summarize(
        _ request: AIChatRequest,
        redeem: (@Sendable () throws -> Void)? = nil
    ) async throws -> AIChatResponse {
        try Task.checkCancellation()
        let initialAuthorization = authorization()
        guard initialAuthorization.isGranted else {
            throw AISearchError.configurationChanged
        }
        let requiredEpoch = initialAuthorization.epoch
        try ensureSummaryPolicy(expectedEpoch: requiredEpoch)

        let expected = acceptedKeyContext
        let bound = try await resolveKey(expected)
        try Task.checkCancellation()
        try acceptBoundKey(bound, expected: expected)

        let key = bound.key
        guard !key.isEmpty || settings.aiProvider == AIProvider.ollamaCloud.rawValue else {
            throw AISearchError.noKey
        }
        // Re-check after the key read: consent may have been withdrawn, the
        // provider may have changed, or a different key may have been saved
        // while the vault was opening.
        try ensureSummaryPolicy(expectedEpoch: requiredEpoch)

        let connection = settings.resolvedAIConnection
        let model = settings.effectiveAISearchModel
            .trimmingCharacters(in: .whitespacesAndNewlines)
        guard !model.isEmpty else { throw AISearchError.noModel }

        let client: any AIChatClienting
        if usesProductionSummaryClient {
            let price = connection.customPrice
                ?? AIPriceCatalog.price(for: connection.providerID, model: model)
            let store = quotaStore
            var automaticQuota = AIChatQuota.tracked(
                origin: .aiSearch,
                policy: settings.aiQuotaPolicy,
                price: price,
                store: store
            )
            // Unlike older callers, an automatic attempt cancelled or refused
            // before the transport is fully released, not just its cost.
            automaticQuota.releaseBeforeDispatch = { reservation in
                _ = store.releaseUnused(reservation)
            }
            client = AIChatClientFactory.metered(
                origin: .aiSearch,
                policy: settings.aiQuotaPolicy,
                price: price,
                connection: connection,
                apiKey: key,
                model: model,
                thinking: .providerDefault,
                timeout: 15,
                quota: automaticQuota,
                allowsHiddenRetry: false,
                authorizeBeforeDispatch: { [weak self] in
                    guard let self else { throw AISearchError.configurationChanged }
                    try await MainActor.run {
                        try self.ensureSummaryPolicy(expectedEpoch: requiredEpoch)
                    }
                }
            )
        } else {
            client = makeSummaryClient(connection, key, model)
        }
        return try await client.complete(request, redeem: redeem)
    }

    /// Prepares a strict, pre-reserved summary run after the same live
    /// authorization and credential binding checks as `summarize`.
    ///
    /// When `offeringTools` is true, two dispatches are reserved atomically.
    /// If pricing is unknown or the pair is not affordable, the run falls back
    /// to a single answer-only reservation with `toolPathEnabled == false`.
    func beginStrictSummaryRun(
        offeringTools: Bool,
        request: AIChatRequest,
        followUpMaxTokens: Int? = nil
    ) async throws -> ReaderAutoSearchStrictSummaryRun {
        try Task.checkCancellation()
        let initialAuthorization = authorization()
        guard initialAuthorization.isGranted else {
            throw AISearchError.configurationChanged
        }
        let requiredEpoch = initialAuthorization.epoch
        try ensureSummaryPolicy(expectedEpoch: requiredEpoch)

        let expected = acceptedKeyContext
        let bound = try await resolveKey(expected)
        try Task.checkCancellation()
        try acceptBoundKey(bound, expected: expected)

        let key = bound.key
        guard !key.isEmpty || settings.aiProvider == AIProvider.ollamaCloud.rawValue else {
            throw AISearchError.noKey
        }
        try ensureSummaryPolicy(expectedEpoch: requiredEpoch)

        let connection = settings.resolvedAIConnection
        let model = settings.effectiveAISearchModel
            .trimmingCharacters(in: .whitespacesAndNewlines)
        guard !model.isEmpty else { throw AISearchError.noModel }

        let price = connection.customPrice
            ?? AIPriceCatalog.price(for: connection.providerID, model: model)
        let policy = settings.aiQuotaPolicy
        let store = quotaStore
        let system = request.messages.filter { $0.role == .system }
            .map(\.content).joined(separator: "\n")
        let user = request.messages.filter { $0.role != .system }
            .map(\.content).joined(separator: "\n")
        let inputTokens = AICostEstimator.estimateInputTokens(system: system, user: user)

        func estimatedCost(maxOutputTokens: Int) -> Int64 {
            guard let price else { return 0 }
            return AICostEstimator.reserveMicros(
                inputTokens: inputTokens,
                maxOutputTokens: max(1, maxOutputTokens),
                price: price
            )
        }

        let firstCost = estimatedCost(maxOutputTokens: request.maxTokens)
        let secondCost = estimatedCost(maxOutputTokens: followUpMaxTokens ?? request.maxTokens)

        let reservations: [AIQuotaStore.Reservation]
        let toolPathEnabled: Bool
        if offeringTools, price != nil,
           let pair = store.reserveTrackedPair(
               .aiSearch,
               policy: policy,
               firstCostMicros: firstCost,
               secondCostMicros: secondCost
           ) {
            reservations = [pair.0, pair.1]
            toolPathEnabled = true
        } else {
            guard let single = store.reserveTrackedDispatches(
                .aiSearch,
                policy: policy,
                reservedCostsMicros: [firstCost]
            )?.first else {
                throw AISearchError.quotaUnavailable
            }
            reservations = [single]
            toolPathEnabled = false
        }

        let pool = AIChatPreReservedQuotaPool(
            reservations: reservations,
            store: store,
            price: price,
            policy: policy
        )
        let authorizeDispatch: @Sendable () async throws -> Void = { [weak self] in
            guard let self else { throw AISearchError.configurationChanged }
            try await MainActor.run {
                try self.ensureSummaryPolicy(expectedEpoch: requiredEpoch)
            }
        }
        let quota = pool.makeQuota()
        let client: any AIChatClienting
        if let makeStrictSummaryClient {
            client = makeStrictSummaryClient(connection, key, model, quota, authorizeDispatch)
        } else {
            client = AIChatClientFactory.metered(
                origin: .aiSearch,
                policy: policy,
                price: price,
                connection: connection,
                apiKey: key,
                model: model,
                thinking: .providerDefault,
                timeout: 15,
                quota: quota,
                allowsHiddenRetry: false,
                authorizeBeforeDispatch: authorizeDispatch
            )
        }
        return ReaderAutoSearchStrictSummaryRun(
            client: client,
            pool: pool,
            price: price,
            toolPathEnabled: toolPathEnabled,
            reservedDispatches: reservations.count
        )
    }

    func makeService(localResults: [ReaderAutoSearchLocalResult]) -> ReaderAutoSearchService {
        var limits = ReaderAutoSearchLimits.standard
        if !summaryPossible {
            // No summary can be made: do not fetch pages just to discard them.
            // The search stage still runs and its candidates stay valid.
            limits.targetReadPages = 0
            limits.maxReadDispatches = 0
            // Nothing will wait for the model, so do not reserve its slice of
            // the 15-second deadline.
            limits.summaryReserve = 0
        }
        let searchSettings = ReaderAutoSearchSearchSettings(
            enabledProviders: settings.enabledSearchProviders,
            // Automatic traffic never carries a stored key, even when one is
            // configured for manual research.
            keys: [:],
            allowsKeyedDispatch: false,
            automaticDailyLimit: 20
        )
        let router = ResearchServiceAssembly.shared.searchRouter
        // One isolated, in-memory scope per execution. Search and page reads
        // share this exact scope; neither consults the persistent query/page
        // cache or merges with another session. The authorize closure holds the
        // runtime weakly, and the runtime does not retain the scope or service,
        // so no reference cycle is created.
        let initialAuthorization = authorization()
        let scope = SearchRunScope(authorization: initialAuthorization) { [weak self] in
            await self?.authorization() ?? .notGranted
        }
        let fetcher = ReaderAutoSearchStrictFetcher.live(runScope: scope)
        let readHandler = fetcher.readHandler
        let prefetchHandler = fetcher.prefetchHandler
        let language = settings.appLanguage
        let model = summaryPossible ? settings.effectiveAISearchModel : ""
        let summaryBlockReason = self.summaryBlockReason

        return ReaderAutoSearchService(
            dependencies: ReaderAutoSearchDependencies(
                authorize: { [weak self] in
                    await self?.authorization() ?? .notGranted
                },
                networkAvailable: { [authorizationCenter] in
                    await MainActor.run { authorizationCenter.networkSource.isOnline }
                },
                localSearch: { _ in localResults },
                search: { query, configuration, ticket in
                    try await router.search(
                        query,
                        configuration: configuration,
                        maxAttempts: 2,
                        maxProviderAttempts: 1,
                        ticket: ticket,
                        cachePolicy: .runOnly(scope),
                        deadline: ReaderAutoSearchCallBudget.deadline
                    )
                },
                read: readHandler,
                prefetch: prefetchHandler,
                summarize: { [weak self] request in
                    guard let self else { throw AISearchError.configurationChanged }
                    return try await self.summarize(request)
                },
                canDispatchSummary: { [weak self] in
                    await self?.canDispatchSummary() ?? false
                },
                searchSettings: searchSettings,
                language: language,
                model: model,
                thinking: .providerDefault,
                now: { Date() },
                summaryBlock: summaryBlockReason,
                invalidateRun: { scope.invalidate() },
                summaryRuntime: self
            ),
            limits: limits
        )
    }

    // MARK: - Binding

    /// Accepts the credential returned by the resolver, or rejects it.
    ///
    /// `expected` is the context this session already trusts. A different
    /// context is accepted only as the single cold-activation transition; every
    /// other difference is a real change and stops the summary.
    private func acceptBoundKey(_ bound: ProviderBoundKey, expected: AIKeyContext) throws {
        if bound.context == expected {
            guard settings.isCurrentAIKey(bound) else {
                throw AISearchError.configurationChanged
            }
            if let acceptedKey, acceptedKey != bound.key {
                throw AISearchError.configurationChanged
            }
        } else {
            guard isVerifiedActivation(bound, from: expected) else {
                throw AISearchError.configurationChanged
            }
            didAcceptActivation = true
            acceptedKeyContext = bound.context
        }
        acceptedKey = bound.key
    }

    private func isVerifiedActivation(
        _ bound: ProviderBoundKey,
        from expected: AIKeyContext
    ) -> Bool {
        guard !didAcceptActivation,
              bound.context != expected,
              bound.context.revision != expected.revision,
              sameIdentity(bound.context, expected),
              bound.context == settings.aiKeyContext,
              settings.isCurrentAIKey(bound),
              !bound.key.isEmpty || settings.aiProvider == AIProvider.ollamaCloud.rawValue
        else { return false }
        return true
    }

    private func sameIdentity(_ lhs: AIKeyContext, _ rhs: AIKeyContext) -> Bool {
        lhs.providerID == rhs.providerID
            && lhs.account == rhs.account
            && lhs.endpointIdentity == rhs.endpointIdentity
    }

    // MARK: - Policy

    private func ensureSummaryPolicy(expectedEpoch: Int? = nil) throws {
        try Task.checkCancellation()
        guard summaryPossible,
              Self.summaryBlock(for: settings) == nil,
              settings.readerAutoSearchConsent.allowsExternalDispatch
        else { throw AISearchError.configurationChanged }
        guard !isPrivateContext, !InterestController.shared.privateReading else {
            throw AISearchError.configurationChanged
        }
        guard authorizationCenter.networkSource.isOnline else {
            throw AISearchError.configurationChanged
        }
        let currentAuthorization = authorization()
        guard currentAuthorization.isGranted,
              expectedEpoch == nil || currentAuthorization.epoch == expectedEpoch else {
            throw AISearchError.configurationChanged
        }
        let model = settings.effectiveAISearchModel
            .trimmingCharacters(in: .whitespacesAndNewlines)
        guard model == boundModel else {
            throw AISearchError.configurationChanged
        }
        guard Self.configurationIdentity(for: settings) == boundConfigurationIdentity else {
            throw AISearchError.configurationChanged
        }

        let current = settings.aiKeyContext
        if current != acceptedKeyContext {
            // Before the first key is bound, a bare revision roll (for example
            // a catalog refresh that finished between submit and this call) is
            // not a credential change. Accept the newer context only while the
            // identity and model are unchanged; the following read will bind
            // the current key to it. Once bound, only the activation path in
            // `acceptBoundKey` may move the context forward.
            let canAdoptUnboundContext = acceptedKey == nil && !didAcceptActivation
            guard canAdoptUnboundContext, sameIdentity(current, acceptedKeyContext) else {
                throw AISearchError.configurationChanged
            }
            acceptedKeyContext = current
        }

        if let acceptedKey, acceptedKey != (settings.usableCachedAPIKey ?? "") {
            // The in-memory credential no longer matches the one bound to this
            // session. A rotation or deletion is a real change.
            throw AISearchError.configurationChanged
        }
    }
}
