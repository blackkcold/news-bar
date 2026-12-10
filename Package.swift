// swift-tools-version:5.9
import PackageDescription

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
    ],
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
            dependencies: ["CSQLite", "NewsBarAgentProtocol", "NewsBarCore", .product(name: "Sparkle", package: "Sparkle")],
            path: "Sources/NewsBar",
            resources: [.process("Resources")]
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
            dependencies: ["NewsBar", "NewsBarAgentProtocol", "NewsBarCore"],
            path: "Tests/NewsBarTests",
            // Tests read these from #filePath; excluding them from the bundle
            // keeps the build free of "unhandled resource" warnings.
            exclude: ["Fixtures"]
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
            dependencies: ["NewsBar", "NewsBarCore"],
            path: "Tests/NewsBarHeadlessTests",
            exclude: ["Fixtures"]
        ),
    ]
)
