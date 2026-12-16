import AppKit
import SwiftUI
import XCTest
@testable import NewsBar

@MainActor
final class ReaderAuxiliaryRailRenderingTests: XCTestCase {
    private let pageContext = PageSummaryPanelContext(
        title: "A new view of technology",
        url: "https://www.ifanr.com/story",
        isPrivate: false,
        language: .en
    )

    private func waitUntil(
        timeout: TimeInterval = 2,
        _ condition: @MainActor () -> Bool
    ) async {
        let deadline = Date().addingTimeInterval(timeout)
        while !condition(), Date() < deadline {
            try? await Task.sleep(for: .milliseconds(10))
        }
    }

    func testRailRendersSearchTabAcrossThemes() throws {
        let output = URL(fileURLWithPath: FileManager.default.currentDirectoryPath)
            .appendingPathComponent(".build/auxiliary-rail-ui-validation")
        try FileManager.default.createDirectory(at: output, withIntermediateDirectories: true)

        for (name, theme, scheme) in [
            ("rail-search-modern-light", AppTheme.modern, ColorScheme.light),
            ("rail-search-modern-dark", AppTheme.modern, ColorScheme.dark),
            ("rail-search-retro", AppTheme.retroEditorial, ColorScheme.light),
        ] {
            let settings = AppSettings()
            settings.appTheme = theme
            let auxiliary = ReaderAuxiliaryModel()
            auxiliary.open(.search)
            let rail = ReaderAuxiliaryRail(
                auxiliary: auxiliary,
                searchModel: AISearchPanelModel(privacyAcknowledged: false),
                quickSearchModel: QuickSearchModel(),
                autoSearchModel: ReaderAutoSearchSessionModel(),
                archiveController: AISearchArchiveController(),
                activeNewsItems: [],
                readingHistory: [],
                pageContext: pageContext,
                language: .en,
                isActiveTab: true,
                onOpenResult: { _ in },
                onOpenSource: { _ in },
                onConfigureAI: {},
                onClose: {},
                onOpenCitation: { _ in },
                onSwitchToReaderMode: {}
            )
            .environment(settings)
            .environment(\.newsBarTheme, theme)
            .preferredColorScheme(scheme)
            .frame(width: 360, height: 520)

            let image = try Self.render(rail, size: CGSize(width: 360, height: 520))
            XCTAssertGreaterThan(image.count, 500, "\(name) should render")
            try image.write(to: output.appendingPathComponent("\(name).png"))
        }
    }

    func testRailRendersOverviewTabAtTwoHeights() async throws {
        let output = URL(fileURLWithPath: FileManager.default.currentDirectoryPath)
            .appendingPathComponent(".build/auxiliary-rail-ui-validation")
        try FileManager.default.createDirectory(at: output, withIntermediateDirectories: true)

        for height in [520.0, 720.0] {
            let settings = AppSettings()
            let auxiliary = ReaderAuxiliaryModel()
            auxiliary.open(.overview)
            auxiliary.prepareOverview(
                context: ReaderOverviewContext(
                    title: pageContext.title,
                    url: pageContext.url,
                    isPrivate: false,
                    language: .en
                )
            ) {
                String(repeating: "The article explores on-device AI. ", count: 60)
            }
            await waitUntil { auxiliary.overviewInput != nil }

            let rail = ReaderAuxiliaryRail(
                auxiliary: auxiliary,
                searchModel: AISearchPanelModel(privacyAcknowledged: true),
                quickSearchModel: QuickSearchModel(),
                autoSearchModel: ReaderAutoSearchSessionModel(),
                archiveController: AISearchArchiveController(),
                activeNewsItems: [],
                readingHistory: [],
                pageContext: pageContext,
                language: .en,
                isActiveTab: true,
                onOpenResult: { _ in },
                onOpenSource: { _ in },
                onConfigureAI: {},
                onClose: {},
                onOpenCitation: { _ in },
                onSwitchToReaderMode: {}
            )
            .environment(settings)
            .environment(\.newsBarTheme, AppTheme.modern)
            .preferredColorScheme(.light)
            .frame(width: 360, height: height)

            let image = try Self.render(rail, size: CGSize(width: 360, height: height))
            XCTAssertGreaterThan(image.count, 500, "overview at \(height) should render")
            try image.write(to: output.appendingPathComponent("rail-overview-\(Int(height)).png"))
        }
    }

    func testRailSearchChromeFitsThreeFortyAndThreeSixtyWidths() throws {
        let output = URL(fileURLWithPath: FileManager.default.currentDirectoryPath)
            .appendingPathComponent(".build/auxiliary-rail-ui-validation")
        try FileManager.default.createDirectory(at: output, withIntermediateDirectories: true)

        for width in [CGFloat(340), CGFloat(360)] {
            for (name, theme, scheme) in [
                ("rail-\(Int(width))-modern-light", AppTheme.modern, ColorScheme.light),
                ("rail-\(Int(width))-modern-dark", AppTheme.modern, ColorScheme.dark),
                ("rail-\(Int(width))-retro", AppTheme.retroEditorial, ColorScheme.light),
            ] {
                let settings = AppSettings()
                settings.appTheme = theme
                let auxiliary = ReaderAuxiliaryModel()
                auxiliary.open(.search)
                let rail = ReaderAuxiliaryRail(
                    auxiliary: auxiliary,
                    searchModel: AISearchPanelModel(privacyAcknowledged: false),
                    quickSearchModel: QuickSearchModel(),
                    autoSearchModel: ReaderAutoSearchSessionModel(),
                    archiveController: AISearchArchiveController(),
                    activeNewsItems: [],
                    readingHistory: [],
                    pageContext: pageContext,
                    language: .en,
                    isActiveTab: true,
                    onOpenResult: { _ in },
                    onOpenSource: { _ in },
                    onConfigureAI: {},
                    onClose: {},
                    onOpenCitation: { _ in },
                    onSwitchToReaderMode: {},
                    width: width
                )
                .environment(settings)
                .environment(\.newsBarTheme, theme)
                .preferredColorScheme(scheme)
                .frame(width: width, height: 450)

                let size = CGSize(width: width, height: 450)
                let image = try Self.render(rail, size: size)
                XCTAssertGreaterThan(image.count, 500, "\(name) should render")
                try image.write(to: output.appendingPathComponent("\(name).png"))

                let host = NSHostingView(rootView: rail)
                host.frame = NSRect(origin: .zero, size: size)
                host.layoutSubtreeIfNeeded()
                XCTAssertLessThanOrEqual(host.fittingSize.width, width + 0.5, "\(name) must not overflow")
            }
        }
    }

    func testRailSearchFieldUsesNetWidthMinusAdjacentSubmitAtBothWidths() throws {
        for width in [CGFloat(340), CGFloat(360)] {
            let settings = AppSettings()
            settings.appTheme = .modern
            let auxiliary = ReaderAuxiliaryModel()
            auxiliary.open(.search)
            let rail = ReaderAuxiliaryRail(
                auxiliary: auxiliary,
                searchModel: AISearchPanelModel(privacyAcknowledged: false),
                quickSearchModel: QuickSearchModel(),
                autoSearchModel: ReaderAutoSearchSessionModel(),
                archiveController: AISearchArchiveController(),
                activeNewsItems: [],
                readingHistory: [],
                pageContext: pageContext,
                language: .en,
                isActiveTab: true,
                onOpenResult: { _ in },
                onOpenSource: { _ in },
                onConfigureAI: {},
                onClose: {},
                onOpenCitation: { _ in },
                onSwitchToReaderMode: {},
                width: width
            )
            .environment(settings)
            .environment(\.newsBarTheme, AppTheme.modern)
            .frame(width: width, height: 450)

            let host = NSHostingView(rootView: AnyView(ZStack {
                Color(nsColor: .windowBackgroundColor)
                rail
            }))
            let window = NSWindow(
                contentRect: NSRect(x: 0, y: 0, width: width, height: 450),
                styleMask: [.borderless],
                backing: .buffered,
                defer: false
            )
            window.contentView = host
            host.frame = NSRect(x: 0, y: 0, width: width, height: 450)
            let deadline = Date().addingTimeInterval(1)
            while searchField(in: host) == nil, Date() < deadline {
                RunLoop.current.run(mode: .default, before: Date().addingTimeInterval(0.01))
            }
            host.layoutSubtreeIfNeeded()
            let field = try XCTUnwrap(searchField(in: host), "rail \(Int(width)) must host a search field")
            let windowRect = field.convert(field.bounds, to: nil)
            let rect = host.convert(windowRect, from: nil)
            XCTAssertEqual(rect.minX, ReaderSearchMetrics.horizontalInset, accuracy: 1.0, "\(Int(width))")
            XCTAssertEqual(
                rect.width,
                ReaderSearchMetrics.searchFieldInputWidth(railWidth: width),
                accuracy: 1.0,
                "\(Int(width)) field width"
            )
            let submit = ReaderSearchMetrics.submitRect(railWidth: width)
            XCTAssertLessThanOrEqual(rect.maxX, submit.minX - ReaderSearchMetrics.searchFieldControlGap + 0.5)
            window.contentView = nil
        }
    }

    private func searchField(in root: NSView) -> NSSearchField? {
        if let field = root as? NSSearchField { return field }
        for subview in root.subviews {
            if let found = searchField(in: subview) { return found }
        }
        return nil
    }

    private static func render<Content: View>(_ view: Content, size: CGSize) throws -> Data {
        let host = NSHostingView(rootView: ZStack {
            Color(nsColor: .windowBackgroundColor)
            view
        })
        let window = NSWindow(
            contentRect: NSRect(origin: .zero, size: size),
            styleMask: [.borderless],
            backing: .buffered,
            defer: false
        )
        window.contentView = host
        host.frame = NSRect(origin: .zero, size: size)
        host.layoutSubtreeIfNeeded()
        let bitmap = try XCTUnwrap(host.bitmapImageRepForCachingDisplay(in: host.bounds))
        host.cacheDisplay(in: host.bounds, to: bitmap)
        let data = try XCTUnwrap(bitmap.representation(using: .png, properties: [:]))
        window.contentView = nil
        return data
    }
}
