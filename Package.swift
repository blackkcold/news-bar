// swift-tools-version:5.9
import Foundation
import PackageDescription

// AI Core wiring (v3.14.0).
//
// Default: depend on the published AI Core v1.2.0 SwiftPM product and compile
// the integrated H2 adapter (`NEWSBAR_AI_CORE`).
// Local development: an explicit non-empty NEWSBAR_AI_CORE_PATH selects a
// validated local checkout instead of the remote package, still compiling the
// same integrated adapter.
// Built-in mode: NEWSBAR_AI_CORE_LEGACY=1 removes the AI Core dependency and
// compiles the legacy bridge (`NEWSBAR_AI_CORE_LEGACY`).
// Invalid values, invalid local paths and conflicting switches fail loudly.
let environment = ProcessInfo.processInfo.environment
let rawLegacy = environment["NEWSBAR_AI_CORE_LEGACY"]
let legacyMode: Bool
switch rawLegacy {
case nil, "", "0":
    legacyMode = false
case "1":
    legacyMode = true
default:
    fatalError(
        "NEWSBAR_AI_CORE_LEGACY must be 0 or 1 (got '\(rawLegacy ?? "")'). "
            + "Unset it for the published AI Core v1.2.0 dependency or set 1 for built-in mode."
    )
}
let rawAICorePath = environment["NEWSBAR_AI_CORE_PATH"]?
    .trimmingCharacters(in: .whitespacesAndNewlines)
let hasLocalAICorePath = !(rawAICorePath ?? "").isEmpty
if legacyMode && hasLocalAICorePath {
    fatalError(
        "NEWSBAR_AI_CORE_LEGACY=1 conflicts with NEWSBAR_AI_CORE_PATH. "
            + "Unset one of them: legacy mode has no AI Core dependency."
    )
}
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
                + "or unset it for the published v1.2.0 dependency."
        )
    }
    localAICorePath = resolved
} else {
    localAICorePath = nil
}
let aiCoreDependencies: [Package.Dependency]
if legacyMode {
    aiCoreDependencies = []
} else if let localAICorePath {
    aiCoreDependencies = [.package(name: "ai-core", path: localAICorePath)]
} else {
    aiCoreDependencies = [
        .package(url: "https://github.com/blackkcold/ai-core.git", exact: "1.2.0"),
    ]
}
let aiCoreProduct: [Target.Dependency] = legacyMode
    ? []
    : [.product(name: "AICoreSearch", package: "ai-core")]
// Always emit exactly one compile condition so modes are mutually exclusive
// and cannot reuse another mode's cached Swift module in the same .build path.
let aiCoreSwiftSettings: [SwiftSetting] = legacyMode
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
