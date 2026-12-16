import XCTest
@testable import NewsBar

@MainActor
final class ReaderAutoSearchSessionLifecycleTests: XCTestCase {
    private let consentKey = "readerAutoSearchConsent"
    private let epochKey = "readerAutoSearchConsentEpoch"

    override func setUp() {
        super.setUp()
        TestIsolation.defaults.removeObject(forKey: consentKey)
        TestIsolation.defaults.removeObject(forKey: epochKey)
    }

    override func tearDown() {
        TestIsolation.defaults.removeObject(forKey: consentKey)
        TestIsolation.defaults.removeObject(forKey: epochKey)
        super.tearDown()
    }

    func testPrivateFirstSubmitCannotPromptOrBuild() {
        let settings = AppSettings()
        XCTAssertEqual(settings.readerAutoSearchConsent, .notAsked)
        let session = ReaderAutoSearchSessionModel(
            networkSource: ReaderAutoSearchInMemoryNetworkSource(isOnline: true)
        )
        let built = Locked(false)
        session.makeService = { _, _, _ in
            built.set(true)
            return ReaderAutoSearchService(dependencies: ReaderAutoSearchDependencies())
        }

        session.submit(
            query: "苹果 ai",
            settings: settings,
            isPrivate: true,
            localResults: []
        )

        XCTAssertFalse(session.needsConsent)
        XCTAssertEqual(session.phase, .localOnly)
        XCTAssertEqual(session.localOnlyReason, .privateContent)
        XCTAssertEqual(session.notes, [.privateContent])
        XCTAssertFalse(session.requestedExternal)
        XCTAssertFalse(session.showsResults(for: "苹果 ai"))
        XCTAssertFalse(session.searchedWeb)
        XCTAssertTrue(session.candidates.isEmpty)
        XCTAssertFalse(built.value)
    }

    func testSensitiveQueryBeforeConsentDoesNotPromptOrBuild() {
        let settings = AppSettings()
        let session = ReaderAutoSearchSessionModel(
            networkSource: ReaderAutoSearchInMemoryNetworkSource(isOnline: true)
        )
        let built = Locked(false)
        session.makeService = { _, _, _ in
            built.set(true)
            return ReaderAutoSearchService(dependencies: ReaderAutoSearchDependencies())
        }

        session.submit(
            query: "我的银行卡密码是多少",
            settings: settings,
            isPrivate: false,
            localResults: []
        )

        XCTAssertFalse(session.needsConsent)
        XCTAssertEqual(session.phase, .localOnly)
        XCTAssertEqual(session.localOnlyReason, .privateContent)
        XCTAssertFalse(session.requestedExternal)
        XCTAssertFalse(built.value)
    }

    func testOfflineRestrictedSubmitRestoresIdleOnlyAfterReconnect() {
        let network = ReaderAutoSearchInMemoryNetworkSource(isOnline: false)
        let session = ReaderAutoSearchSessionModel(networkSource: network)
        let settings = AppSettings()
        settings.readerAutoSearchConsent = .granted
        let built = Locked(false)
        session.makeService = { _, _, _ in
            built.set(true)
            return ReaderAutoSearchService(dependencies: ReaderAutoSearchDependencies())
        }

        session.submit(
            query: "苹果 发布会",
            settings: settings,
            isPrivate: false,
            localResults: []
        )
        XCTAssertEqual(session.phase, .localOnly)
        XCTAssertEqual(session.localOnlyReason, .offline)
        XCTAssertEqual(session.notes, [.offline])
        XCTAssertTrue(session.requestedExternal)
        XCTAssertFalse(built.value)

        network.setOnline(true)
        XCTAssertEqual(session.phase, .idle)
        XCTAssertNil(session.localOnlyReason)
        XCTAssertTrue(session.notes.isEmpty)
        XCTAssertFalse(session.requestedExternal)
        XCTAssertEqual(session.query, "苹果 发布会")
        XCTAssertFalse(built.value)
    }

    func testConsentRevocationInvalidatesRunningSession() async {
        let network = ReaderAutoSearchInMemoryNetworkSource(isOnline: true)
        let session = ReaderAutoSearchSessionModel(networkSource: network)
        let settings = AppSettings()
        settings.readerAutoSearchConsent = .granted
        session.makeService = { _, _, _ in
            ReaderAutoSearchService(dependencies: ReaderAutoSearchDependencies(
                authorize: { .granted(epoch: 1) },
                networkAvailable: { true },
                search: { _, _, _ in
                    while !Task.isCancelled {
                        try? await Task.sleep(nanoseconds: 20_000_000)
                    }
                    throw CancellationError()
                },
                searchSettings: ReaderAutoSearchSearchSettings(enabledProviders: [.tavily]),
                model: "test-model"
            ))
        }

        session.submit(
            query: "iPhone 17 销量",
            settings: settings,
            isPrivate: false,
            localResults: []
        )
        XCTAssertEqual(session.phase, .running)

        settings.readerAutoSearchConsent = .localOnly
        for _ in 0..<50 where session.phase == .running {
            await Task.yield()
        }
        XCTAssertEqual(session.phase, .invalidated)
        XCTAssertEqual(session.localOnlyReason, .notAuthorized)
        XCTAssertEqual(session.notes, [.notAuthorized])
        XCTAssertFalse(session.requestedExternal)
        XCTAssertTrue(session.candidates.isEmpty)
        XCTAssertTrue(session.pages.isEmpty)
        XCTAssertNil(session.summary)
        XCTAssertNil(session.summaryEvidence)
    }

    func testPagePrivacyHandoffInvalidatesExternalSession() async {
        let network = ReaderAutoSearchInMemoryNetworkSource(isOnline: true)
        let session = ReaderAutoSearchSessionModel(networkSource: network)
        let settings = AppSettings()
        settings.readerAutoSearchConsent = .granted
        session.makeService = { _, _, _ in
            ReaderAutoSearchService(dependencies: ReaderAutoSearchDependencies(
                authorize: { .granted(epoch: 1) },
                networkAvailable: { true },
                search: { _, _, _ in
                    while !Task.isCancelled {
                        try? await Task.sleep(nanoseconds: 20_000_000)
                    }
                    throw CancellationError()
                },
                searchSettings: ReaderAutoSearchSearchSettings(enabledProviders: [.tavily]),
                model: "test-model"
            ))
        }

        session.submit(
            query: "iPhone 17 销量",
            settings: settings,
            isPrivate: false,
            localResults: []
        )
        session.updatePagePrivacy(true)

        XCTAssertEqual(session.phase, .invalidated)
        XCTAssertEqual(session.localOnlyReason, .privateContent)
        XCTAssertEqual(session.notes, [.privateContent])
        XCTAssertFalse(session.requestedExternal)
    }

    private final class Locked: @unchecked Sendable {
        private let lock = NSLock()
        private var stored: Bool

        init(_ value: Bool) { stored = value }

        var value: Bool {
            lock.lock()
            defer { lock.unlock() }
            return stored
        }

        func set(_ value: Bool) {
            lock.lock()
            stored = value
            lock.unlock()
        }
    }
}
