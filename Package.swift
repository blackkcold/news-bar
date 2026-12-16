// swift-tools-version:5.9
import Foundation
import PackageDescription

// Optional local AI Core development wiring (N1/N2).
//
// The default manifest has no AI Core dependency and compiles the built-in
// bridge. Setting NEWSBAR_AI_CORE_PATH to an ai-core checkout adds the local
// SwiftPM package, its AICoreSearch product, and an explicit compile-time
// define to the app and test targets that need it. The define is authoritative:
// a stale AICoreSearch module left in the same .build directory cannot activate
// the integration when the environment variable is absent, and a set variable
// with a missing checkout fails the manifest loudly instead of silently falling
// back. No remote version is invented and Sparkle stays pinned/unchanged.
let rawAICorePath = ProcessInfo.processInfo.environment["NEWSBAR_AI_CORE_PATH"]?
    .trimmingCharacters(in: .whitespacesAndNewlines)
let localAICorePath: String?
if let rawAICorePath, !rawAICorePath.isEmpty {
    let expanded = (rawAICorePath as NSString).expandingTildeInPath
    let packageRoot = URL(fileURLWithPath: #filePath).deletingLastPathComponent()
    let resolved = expanded.hasPrefix("/")
        ? URL(fileURLWithPath: expanded).standardized.path
        : packageRoot.appendingPathComponent(expanded).standardized.path
    let manifestPath = URL(fileURLWithPath: resolved)
        .appendingPathComponent("Package.swift")
        .path
    guard FileManager.default.fileExists(atPath: manifestPath) else {
        fatalError(
            "NEWSBAR_AI_CORE_PATH is set to '\(rawAICorePath)' (resolved to '\(resolved)') "
                + "but no Package.swift exists there. Point it at the local ai-core checkout "
                + "or unset it for the default build."
        )
    }
    localAICorePath = resolved
} else {
    localAICorePath = nil
}
let aiCoreDependencies: [Package.Dependency] = localAICorePath.map { path -> [Package.Dependency] in
    [.package(name: "AICoreSearch", path: path)]
} ?? []
let aiCoreProduct: [Target.Dependency] = localAICorePath == nil
    ? []
    : [.product(name: "AICoreSearch", package: "AICoreSearch")]
// Always emit one of two distinct settings so switching between local
// integration and the default build changes the compile command signature and
// cannot reuse the other mode's cached Swift module from the same .build path.
let aiCoreSwiftSettings: [SwiftSetting] = localAICorePath == nil
    ? [.define("NEWSBAR_AI_CORE_LEGACY")]
    : [.define("NEWSBAR_AI_CORE")]

let package = Package(
    name: "NewsBar",
    platforms: [.macOS("15.0")],
    products: [
        // The app product keeps the historical binary name. Its target is a
        // thin synchronous entry; all app code lives in the `NewsBar` library.
        .executable(name: "NewsBar", targets: ["NewsBarMain"]),
    ],
    dependencies: [
        // Sparkle 2 drives in-place updates: appcast discovery, EdDSA
        // verification, delta application and the standard update UI.
        .package(url: "https://github.com/sparkle-project/Sparkle", from: "2.10.1"),
    ] + aiCoreDependencies,
    targets: [
        .systemLibrary(name: "CSQLite", path: "Sources/CSQLite"),
        .target(
            name: "NewsBarAgentProtocol",
            path: "Sources/NewsBarAgentProtocol"
        ),
        // Pure query normalization and local text scoring. No storage, I/O or
        // UI so both the reader and the workspace index can share one matcher
        // without pulling in app models.
        .target(
            name: "NewsBarCore",
            path: "Sources/NewsBarCore"
        ),
        // The app code is a library so both the thin AppKit entry and the
        // headless agent executable can share it. Keeping the module name
        // `NewsBar` preserves @testable imports and the resource bundle name.
        .target(
            name: "NewsBar",
            dependencies: [
                "CSQLite",
                "NewsBarAgentProtocol",
                "NewsBarCore",
                .product(name: "Sparkle", package: "Sparkle"),
            ] + aiCoreProduct,
            path: "Sources/NewsBar",
            resources: [.process("Resources")],
            swiftSettings: aiCoreSwiftSettings
        ),
        .executableTarget(
            name: "NewsBarMain",
            dependencies: ["NewsBar"],
            path: "Sources/NewsBarMain"
        ),
        .executableTarget(
            name: "NewsBarAgent",
            dependencies: ["NewsBar"],
            path: "Sources/NewsBarAgent"
        ),
        // Read-only replay of stored research verification. Kept separate from
        // the agent so auditing a change never brings up the app or its stores.
        .executableTarget(
            name: "NewsBarAudit",
            dependencies: ["NewsBar"],
            path: "Sources/NewsBarAudit"
        ),
        .executableTarget(
            name: "WeiboLabelCLI",
            path: "Sources/WeiboLabelCLI"
        ),
        .executableTarget(
            name: "newsbarctl",
            dependencies: ["NewsBarAgentProtocol"],
            path: "Sources/newsbarctl"
        ),
        .testTarget(
            name: "NewsBarTests",
            dependencies: ["NewsBar", "NewsBarAgentProtocol", "NewsBarCore"] + aiCoreProduct,
            path: "Tests/NewsBarTests",
            // Tests read these from #filePath; excluding them from the bundle
            // keeps the build free of "unhandled resource" warnings.
            exclude: ["Fixtures"],
            swiftSettings: aiCoreSwiftSettings
        ),
        // Pure Core checks for query normalization and scoring. No app target,
        // resources or WebKit is linked.
        .testTarget(
            name: "NewsBarCoreTests",
            dependencies: ["NewsBarCore"],
            path: "Tests/NewsBarCoreTests"
        ),
        // Headless checks an agent can run without opening a window or
        // touching the running app's stores. Kept in its own target so
        // `swift test --filter AgentHeadlessTests` never runs the rendering
        // suite by accident.
        .testTarget(
            name: "NewsBarHeadlessTests",
            dependencies: ["NewsBar", "NewsBarCore"] + aiCoreProduct,
            path: "Tests/NewsBarHeadlessTests",
            exclude: ["Fixtures"],
            swiftSettings: aiCoreSwiftSettings
        ),
    ]
)
