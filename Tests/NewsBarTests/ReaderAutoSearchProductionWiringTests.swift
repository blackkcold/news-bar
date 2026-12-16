import XCTest
@testable import NewsBar

/// Regression checks for the production wiring that the side window uses:
/// consent is explicit, a local-only or private session never builds a service,
/// and the consent epoch advances so an older run cannot resume.
@MainActor
final class ReaderAutoSearchProductionWiringTests: XCTestCase {
    private let consentKey = "readerAutoSearchConsent"
    private let epochKey = "readerAutoSearchConsentEpoch"
    private let searchEnabledKey = "aiSearchEnabled"
    private let searchUseWebKey = "aiSearchUseWeb"
    private var previousSearchEnabled: Any?
    private var previousSearchUseWeb: Any?

    override func setUp() {
        super.setUp()
        TestIsolation.defaults.removeObject(forKey: consentKey)
        TestIsolation.defaults.removeObject(forKey: epochKey)
        previousSearchEnabled = TestIsolation.defaults.object(forKey: searchEnabledKey)
        previousSearchUseWeb = TestIsolation.defaults.object(forKey: searchUseWebKey)
    }

    override func tearDown() {
        TestIsolation.defaults.removeObject(forKey: consentKey)
        TestIsolation.defaults.removeObject(forKey: epochKey)
        if let previousSearchEnabled {
            TestIsolation.defaults.set(previousSearchEnabled, forKey: searchEnabledKey)
        } else {
            TestIsolation.defaults.removeObject(forKey: searchEnabledKey)
        }
        if let previousSearchUseWeb {
            TestIsolation.defaults.set(previousSearchUseWeb, forKey: searchUseWebKey)
        } else {
            TestIsolation.defaults.removeObject(forKey: searchUseWebKey)
        }
        previousSearchEnabled = nil
        previousSearchUseWeb = nil
        super.tearDown()
    }

    func testFirstSubmitOnlyAsksForConsent() {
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

        session.submit(query: "苹果 发布会", settings: settings, isPrivate: false, localResults: [])

        XCTAssertTrue(session.needsConsent)
        XCTAssertFalse(built.value)
        XCTAssertEqual(session.phase, .idle)
        XCTAssertTrue(session.candidates.isEmpty)
    }

    func testLocalOnlyConsentNeverBuildsOrDispatches() {
        let settings = AppSettings()
        settings.readerAutoSearchConsent = .localOnly

        let session = ReaderAutoSearchSessionModel(
            networkSource: ReaderAutoSearchInMemoryNetworkSource(isOnline: true)
        )
        let built = Locked(false)
        session.makeService = { _, _, _ in
            built.set(true)
            return ReaderAutoSearchService(dependencies: ReaderAutoSearchDependencies())
        }

        session.submit(query: "苹果 发布会", settings: settings, isPrivate: false, localResults: [])

        XCTAssertFalse(built.value)
        XCTAssertEqual(session.phase, .localOnly)
        XCTAssertFalse(session.requestedExternal)
        XCTAssertFalse(session.needsConsent)
    }

    func testPrivateArticleNeverBuildsEvenWithGrant() {
        let settings = AppSettings()
        settings.readerAutoSearchConsent = .granted

        let session = ReaderAutoSearchSessionModel(
            networkSource: ReaderAutoSearchInMemoryNetworkSource(isOnline: true)
        )
        let built = Locked(false)
        session.makeService = { _, _, _ in
            built.set(true)
            return ReaderAutoSearchService(dependencies: ReaderAutoSearchDependencies())
        }

        session.submit(query: "苹果 发布会", settings: settings, isPrivate: true, localResults: [])

        XCTAssertFalse(built.value)
        XCTAssertEqual(session.phase, .localOnly)
        XCTAssertEqual(session.localOnlyReason, .privateContent)
        // The rail keeps the section so it can explain why a private article is
        // never searched; no service is built, so nothing can be dispatched.
        XCTAssertTrue(session.requestedExternal)
        XCTAssertTrue(session.showsResults(for: "苹果 发布会"))
        XCTAssertEqual(session.notes, [.privateContent])
        XCTAssertTrue(session.candidates.isEmpty)
    }

    func testConsentEpochAdvancesOnEveryChange() {
        let settings = AppSettings()
        let start = settings.readerAutoSearchConsentEpoch

        settings.readerAutoSearchConsent = .granted
        let granted = settings.readerAutoSearchConsentEpoch
        XCTAssertGreaterThan(granted, start)

        settings.readerAutoSearchConsent = .localOnly
        let revoked = settings.readerAutoSearchConsentEpoch
        XCTAssertGreaterThan(revoked, granted)

        settings.readerAutoSearchConsent = .granted
        XCTAssertGreaterThan(settings.readerAutoSearchConsentEpoch, revoked)
    }

    func testSummaryIsImpossibleWhenAIWebScopeIsOff() {
        let settings = AppSettings()
        settings.aiSearchUseWeb = false
        settings.aiSearchEnabled = true
        settings.readerAutoSearchConsent = .granted

        let runtime = ReaderAutoSearchRuntime(settings: settings, isPrivateContext: false)
        XCTAssertFalse(runtime.summaryPossible)
    }

    private final class Locked: @unchecked Sendable {
        private let lock = NSLock()
        private var stored: Bool

        init(_ value: Bool) {
            stored = value
        }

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
