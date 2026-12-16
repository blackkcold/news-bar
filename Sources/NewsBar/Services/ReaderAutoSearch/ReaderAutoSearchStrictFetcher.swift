import Foundation

/// Production `read` adapter with a provable HTTP ceiling.
///
/// `PageReader.readOutcome` can spend more than one request per call: Firecrawl,
/// then the direct reader, whose redirect loop performs one request per hop,
/// then Parallel MCP. The side window promises at most five real fetches, so
/// this adapter uses a strict automatic mode instead:
///
/// 1. provider inline content (zero requests);
/// 2. the shared page cache (default policy) or only this run's in-memory
///    materials when a `runScope` is supplied (zero requests);
/// 3. exactly one direct HTTPS GET, with redirects denied by `PrivateHTTP`.
///
/// The initial URL passes the same checks the direct reader applies: HTTPS,
/// port 443, no credentials, a public host, and DNS answers that are all
/// public. A 3xx response is a failure, not a hop. There is no retry, no
/// Firecrawl call and no MCP fallback, so one `read` is at most one real HTTP
/// request. Five read dispatches therefore cannot exceed five real requests.
struct ReaderAutoSearchStrictFetcher: Sendable {
    typealias CacheLookup = @Sendable (_ canonicalURL: String) async -> ResearchDocument?
    typealias Resolver = DirectHTMLReader.Resolver
    typealias Transport = @Sendable (URLRequest) async throws -> (Data, HTTPURLResponse)

    let cache: CacheLookup
    let resolver: Resolver
    let transport: Transport
    let now: @Sendable () -> Date
    /// When present, prefetch/read use only this run's inline/in-memory
    /// material, never `cache`, and every HTTP send passes the run scope's
    /// pre-dispatch authorization barrier. `nil` keeps the historical shared
    /// page-cache path for existing callers.
    let runScope: SearchRunScope?

    init(
        cache: @escaping CacheLookup,
        resolver: @escaping Resolver = DirectHTMLReader.liveResolver,
        transport: @escaping Transport = ReaderAutoSearchStrictFetcher.liveTransport,
        now: @escaping @Sendable () -> Date = { Date() },
        runScope: SearchRunScope? = nil
    ) {
        self.cache = cache
        self.resolver = resolver
        self.transport = transport
        self.now = now
        self.runScope = runScope
    }

    /// The wiring the UI should use. Only the cache lookup of the supplied
    /// reader is used; its scrape/MCP capabilities are never invoked.
    static func live(
        pageReader: PageReader = ResearchServiceAssembly.shared.basePageReader
    ) -> ReaderAutoSearchStrictFetcher {
        ReaderAutoSearchStrictFetcher(
            cache: { canonical in
                await pageReader.cachedDocument(canonicalURL: canonical)
            }
        )
    }

    /// Run-isolated production wiring for one side-window session. It does not
    /// capture the shared page cache/page reader at all.
    static func live(runScope: SearchRunScope) -> ReaderAutoSearchStrictFetcher {
        ReaderAutoSearchStrictFetcher(
            cache: { _ in nil },
            runScope: runScope
        )
    }

    /// Isolated factory for tests or callers that inject resolver/transport.
    static func runOnly(
        _ runScope: SearchRunScope,
        resolver: @escaping Resolver = DirectHTMLReader.liveResolver,
        transport: @escaping Transport = ReaderAutoSearchStrictFetcher.liveTransport,
        now: @escaping @Sendable () -> Date = { Date() }
    ) -> ReaderAutoSearchStrictFetcher {
        ReaderAutoSearchStrictFetcher(
            cache: { _ in nil },
            resolver: resolver,
            transport: transport,
            now: now,
            runScope: runScope
        )
    }

    /// Drop-in `ReaderAutoSearchPageReader.ReadHandler`.
    var readHandler: ReaderAutoSearchPageReader.ReadHandler {
        { hit in try await read(hit) }
    }

    /// Zero-dispatch prefetch used while the first candidate batch is still
    /// being completed. It only returns content the provider already supplied
    /// or the app already cached; it never opens a socket, so a pre-read can
    /// overlap aggregation without spending the five-request budget.
    var prefetchHandler: @Sendable (SearchHit) async -> PageReadOutcome? {
        { hit in await prefetch(hit) }
    }

    func prefetch(_ hit: SearchHit) async -> PageReadOutcome? {
        if Task.isCancelled { return nil }
        if let runScope {
            guard await runScope.verifyAuthorization() else { return nil }
            return prefetchRunOnly(hit, scope: runScope)
        }

        // Zero dispatch: content the search provider already returned.
        if let inline = hit.inlineContent?.trimmingCharacters(in: .whitespacesAndNewlines),
           inline.count >= PageReader.minInlineCharacters {
            return .document(
                ResearchDocument(
                    url: hit.url,
                    title: hit.title,
                    text: String(inline.prefix(DepthProfile.maxPageCharacters)),
                    publishedAt: hit.publishedAt,
                    fetchedAt: now(),
                    source: .inline
                )
            )
        }

        // Zero dispatch: a full page the app already fetched.
        let canonical = ContentIdentity.canonicalURL(hit.url)
        if !canonical.isEmpty,
           let cached = await cache(canonical),
           cached.text.trimmingCharacters(in: .whitespacesAndNewlines).count
               >= PageReader.minScrapedCharacters {
            return .document(cached)
        }
        return nil
    }

    /// Run-only prefetch: inline content from this hit or a document already
    /// obtained inside this same `SearchRunScope`. The shared cache closure is
    /// never consulted.
    private func prefetchRunOnly(_ hit: SearchHit, scope: SearchRunScope) -> PageReadOutcome? {
        if let inline = hit.inlineContent?.trimmingCharacters(in: .whitespacesAndNewlines),
           inline.count >= PageReader.minInlineCharacters {
            let document = ResearchDocument(
                url: hit.url,
                title: hit.title,
                text: String(inline.prefix(DepthProfile.maxPageCharacters)),
                publishedAt: hit.publishedAt,
                fetchedAt: now(),
                source: .inline
            )
            let canonical = ContentIdentity.canonicalURL(hit.url)
            _ = scope.storeDocument(
                document,
                canonicalURL: canonical,
                generation: scope.generation
            )
            guard !scope.isInvalidated else { return nil }
            return .document(document)
        }

        let canonical = ContentIdentity.canonicalURL(hit.url)
        guard !canonical.isEmpty,
              let cached = scope.cachedDocument(canonicalURL: canonical),
              cached.text.trimmingCharacters(in: .whitespacesAndNewlines).count
                  >= PageReader.minScrapedCharacters else {
            return nil
        }
        guard !scope.isInvalidated else { return nil }
        return .document(cached)
    }

    func read(_ hit: SearchHit) async throws -> PageReadOutcome {
        try Task.checkCancellation()
        if let runScope {
            return try await readRunOnly(hit, scope: runScope)
        }

        if let prefetched = await prefetch(hit) {
            return prefetched
        }

        // One dispatch from here on.
        let validation = SecurityPolicies.validatePublicHTTPURL(hit.url)
        guard let url = validation.url, let host = url.host else {
            return .failed(.blocked)
        }
        do {
            try await ensurePublicHost(host)
        } catch let error as PageReadError {
            return .failed(Self.failure(for: error))
        } catch is CancellationError {
            throw CancellationError()
        } catch {
            return .failed(.transport)
        }

        return try await fetch(
            hit: hit,
            url: url,
            host: host,
            permit: nil,
            scope: nil
        )
    }

    /// Run-only read: inline/run memory first, then at most one HTTP GET guarded
    /// by the run scope. A response that completes after revocation or session
    /// invalidation is rejected and never written to the run memory.
    private func readRunOnly(
        _ hit: SearchHit,
        scope: SearchRunScope
    ) async throws -> PageReadOutcome {
        try Task.checkCancellation()
        guard await scope.verifyAuthorization() else { throw CancellationError() }
        if let prefetched = prefetchRunOnly(hit, scope: scope) {
            try Task.checkCancellation()
            guard !scope.isInvalidated else { throw CancellationError() }
            return prefetched
        }

        let validation = SecurityPolicies.validatePublicHTTPURL(hit.url)
        guard let url = validation.url, let host = url.host else {
            return .failed(.blocked)
        }
        do {
            try await ensurePublicHost(host)
        } catch let error as PageReadError {
            return .failed(Self.failure(for: error))
        } catch is CancellationError {
            throw CancellationError()
        } catch {
            return .failed(.transport)
        }
        try Task.checkCancellation()
        let dispatch = await scope.prepareDispatch(ticket: nil)
        guard case .ready(let permit) = dispatch else {
            throw CancellationError()
        }
        try await permit.validateBeforeTransport()
        return try await fetch(
            hit: hit,
            url: url,
            host: host,
            permit: permit,
            scope: scope
        )
    }

    private func fetch(
        hit: SearchHit,
        url: URL,
        host: String,
        permit: SearchDispatchPermit?,
        scope: SearchRunScope?
    ) async throws -> PageReadOutcome {
        var request = URLRequest(url: url)
        request.httpMethod = "GET"
        request.timeoutInterval = DirectHTMLReader.timeout
        request.setValue(
            "text/html,application/xhtml+xml,text/plain,application/xml;q=0.9,*/*;q=0.5",
            forHTTPHeaderField: "Accept"
        )
        request.setValue("NewsBar/1.0 (macOS; Auto Search)", forHTTPHeaderField: "User-Agent")
        request.cachePolicy = .reloadIgnoringLocalCacheData
        request.httpShouldHandleCookies = false

        let data: Data
        let response: HTTPURLResponse
        do {
            (data, response) = try await transport(request)
        } catch is CancellationError {
            throw CancellationError()
        } catch let error as PageReadError {
            return .failed(Self.failure(for: error))
        } catch {
            return .failed(.transport)
        }

        if let scope, let permit {
            try Task.checkCancellation()
            guard await scope.verifyAuthorization(),
                  scope.isActive(generation: permit.generation) else {
                throw CancellationError()
            }
        }

        // `.deny` means `PrivateHTTP` handed a redirect back instead of
        // following it. Following it here would make this read cost two
        // requests, which is exactly what this adapter promises not to do.
        if (300...399).contains(response.statusCode) {
            return .failed(.blocked)
        }
        guard (200...299).contains(response.statusCode) else {
            return .failed(.blocked)
        }
        if let declared = response.value(forHTTPHeaderField: "Content-Length"),
           let length = Int(declared),
           length > DirectHTMLReader.maxResponseBytes {
            return .failed(.unknown)
        }
        guard data.count <= DirectHTMLReader.maxResponseBytes else {
            return .failed(.unknown)
        }

        let contentType = (response.value(forHTTPHeaderField: "Content-Type") ?? "")
            .split(separator: ";", maxSplits: 1)
            .first
            .map { $0.trimmingCharacters(in: .whitespaces).lowercased() } ?? ""
        guard DirectHTMLReader.allowedContentTypes.contains(contentType) else {
            return .failed(.blocked)
        }

        let html = String(decoding: data, as: UTF8.self)
        let text = HTMLTextExtractor.text(from: html)
        guard text.count >= 40 else {
            return .failed(.empty)
        }
        let title = HTMLTextExtractor.title(from: html) ?? host
        let document = ResearchDocument(
            url: url.absoluteString,
            title: String(title.prefix(300)),
            text: String(text.prefix(DepthProfile.maxPageCharacters)),
            publishedAt: hit.publishedAt,
            fetchedAt: now(),
            source: .direct
        )
        if let scope, let permit {
            guard await scope.verifyAuthorization(),
                  scope.storeDocument(
                      document,
                      canonicalURL: document.canonicalURL,
                      generation: permit.generation
                  ) else {
                throw CancellationError()
            }
        }
        return .document(document)
    }

    // MARK: - Security

    /// Mirrors `DirectHTMLReader.ensurePublicHost` for the one URL this adapter
    /// will actually request. Redirects are denied, so there is no later hop to
    /// re-check.
    private func ensurePublicHost(_ host: String) async throws {
        if PublicAddressPolicy.isIPLiteral(host) {
            guard PublicAddressPolicy.isPublicAddress(host) else {
                throw PageReadError.blocked("Non-public IP address")
            }
            return
        }
        let addresses: [String]
        do {
            addresses = try await resolver(host)
        } catch {
            throw PageReadError.dnsFailure(host)
        }
        guard !addresses.isEmpty else {
            throw PageReadError.dnsFailure(host)
        }
        guard addresses.allSatisfy({ PublicAddressPolicy.isPublicAddress($0) }) else {
            throw PageReadError.blocked("Host resolves to a non-public address")
        }
    }

    private static func failure(for error: PageReadError) -> PageReadFailure {
        switch error {
        case .blocked:
            return .blocked
        case .emptyContent:
            return .empty
        case .dnsFailure, .http, .tooLarge, .unsupportedContentType, .redirectLimit:
            return .transport
        }
    }

    // MARK: - Live transport

    static let liveTransport: Transport = { request in
        do {
            return try await PrivateHTTP.data(
                for: request,
                maxBytes: DirectHTMLReader.maxResponseBytes,
                timeout: DirectHTMLReader.timeout,
                redirectPolicy: .deny
            )
        } catch PrivateHTTPError.tooLarge {
            throw PageReadError.tooLarge
        } catch let error as PageReadError {
            throw error
        } catch is CancellationError {
            throw CancellationError()
        } catch {
            throw PageReadError.http(0)
        }
    }
}
