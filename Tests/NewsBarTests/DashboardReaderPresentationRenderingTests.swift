import AppKit
import Observation
import SwiftUI
import XCTest
@testable import NewsBar

/// Manual scheduler intentionally allows a cancelled task's captured
/// completion to be delivered, like an already-enqueued callback.
@MainActor
private final class ManualDismissalScheduler {
    private(set) var delays: [Duration] = []
    private(set) var tasks: [Task<Void, Never>] = []
    private var completions: [@MainActor () -> Void] = []

    func schedule(delay: Duration, finish: @escaping @MainActor () -> Void) -> Task<Void, Never> {
        delays.append(delay)
        completions.append(finish)
        let task = Task<Void, Never> {}
        tasks.append(task)
        return task
    }

    func finish(at index: Int) {
        completions[index]()
    }
}

@MainActor
final class DashboardReaderPresentationRenderingTests: XCTestCase {
    func testOlderDismissalDoesNotFinishNewerDismissal() async throws {
        let scheduler = ManualDismissalScheduler()
        let state = DashboardReaderPresentationState(scheduleDismissal: scheduler.schedule)
        let first = makeRequest(title: "First synthetic article")
        let replacement = makeRequest(title: "Replacement synthetic article")

        state.present(
            request: first,
            size: CGSize(width: 1180, height: 860),
            isWide: true,
            listWidth: 400,
            reduceMotion: false,
            isRetro: false,
            origin: nil
        )
        state.dismiss(reduceMotion: false)
        XCTAssertEqual(state.phase, .dismissing)
        XCTAssertEqual(state.displayedRequest?.id, first.id)
        state.present(
            request: replacement,
            size: CGSize(width: 1180, height: 860),
            isWide: true,
            listWidth: 400,
            reduceMotion: false,
            isRetro: false,
            origin: nil
        )
        state.dismiss(reduceMotion: false)
        XCTAssertEqual(scheduler.delays, [.milliseconds(300), .milliseconds(300)])
        XCTAssertTrue(scheduler.tasks[0].isCancelled)

        // Deliver the old completion despite cancellation. It must not
        // settle the newer dismissal, regardless of actor scheduling.
        scheduler.finish(at: 0)

        XCTAssertEqual(state.phase, .dismissing)
        XCTAssertEqual(state.displayedRequest?.id, replacement.id)
        scheduler.finish(at: 1)
        XCTAssertEqual(state.phase, .idle)
        XCTAssertNil(state.displayedRequest)
    }

    func testOpenThenCloseBeforeFirstYieldDoesNotRevealReader() async throws {
        let scheduler = ManualDismissalScheduler()
        let state = DashboardReaderPresentationState(scheduleDismissal: scheduler.schedule)
        state.present(
            request: makeRequest(title: "Synthetic article"),
            size: CGSize(width: 960, height: 720),
            isWide: false,
            listWidth: 400,
            reduceMotion: false,
            isRetro: false,
            origin: nil
        )
        state.dismiss(reduceMotion: false)

        try await Task.sleep(for: .milliseconds(20))

        XCTAssertEqual(state.phase, .dismissing)
        XCTAssertFalse(state.readerVisible)
        XCTAssertEqual(scheduler.delays, [.milliseconds(300)])
        scheduler.finish(at: 0)
        XCTAssertEqual(state.phase, .idle)
    }

    func testOldHeroCompletionDoesNotClearReplacement() async throws {
        let state = DashboardReaderPresentationState()
        let origin = makeOrigin(title: "Synthetic hero")
        state.present(
            request: makeRequest(title: "First synthetic article"),
            size: CGSize(width: 1180, height: 860),
            isWide: true,
            listWidth: 400,
            reduceMotion: false,
            isRetro: false,
            origin: origin
        )
        let oldHeroID = try XCTUnwrap(state.hero?.id)

        state.dismiss(reduceMotion: false)
        state.present(
            request: makeRequest(title: "Replacement synthetic article"),
            size: CGSize(width: 1180, height: 860),
            isWide: true,
            listWidth: 400,
            reduceMotion: false,
            isRetro: false,
            origin: origin
        )
        let replacementHeroID = try XCTUnwrap(state.hero?.id)

        XCTAssertNotEqual(oldHeroID, replacementHeroID)
        state.finishHero(id: oldHeroID)
        XCTAssertEqual(state.hero?.id, replacementHeroID)

        state.dismiss(reduceMotion: false)
        try await Task.sleep(for: .milliseconds(340))
    }

    func testAccessibilityVisibilityMatchesPresentedPanes() {
        let idle = DashboardReaderPresentationContext(
            phase: .idle,
            isWide: false,
            isReaderCompact: false,
            listObscured: false,
            readerVisible: false
        )
        XCTAssertFalse(idle.browseAccessibilityHidden)
        XCTAssertTrue(idle.readerAccessibilityHidden)

        let compact = DashboardReaderPresentationContext(
            phase: .presented,
            isWide: false,
            isReaderCompact: true,
            listObscured: true,
            readerVisible: true
        )
        XCTAssertTrue(compact.browseAccessibilityHidden)
        XCTAssertFalse(compact.readerAccessibilityHidden)

        let compactDismissal = DashboardReaderPresentationContext(
            phase: .dismissing,
            isWide: false,
            isReaderCompact: false,
            listObscured: true,
            readerVisible: false
        )
        XCTAssertTrue(compactDismissal.browseAccessibilityHidden)
        XCTAssertTrue(compactDismissal.readerAccessibilityHidden)

        let split = DashboardReaderPresentationContext(
            phase: .presented,
            isWide: true,
            isReaderCompact: true,
            listObscured: false,
            readerVisible: true
        )
        XCTAssertFalse(split.browseAccessibilityHidden)
        XCTAssertFalse(split.readerAccessibilityHidden)
    }

    func testReduceMotionSkipsHeroTravel() async throws {
        let state = DashboardReaderPresentationState()
        state.present(
            request: makeRequest(title: "Synthetic article"),
            size: CGSize(width: 1180, height: 860),
            isWide: true,
            listWidth: 400,
            reduceMotion: true,
            isRetro: false,
            origin: makeOrigin(title: "Synthetic hero")
        )

        XCTAssertNil(state.hero)
        try await Task.sleep(for: .milliseconds(20))
        XCTAssertTrue(state.readerVisible)
        state.dismiss(reduceMotion: true)
        try await Task.sleep(for: .milliseconds(220))
    }

    func testReaderGeometryAtCompactAndSplitWidths() async throws {
        let cases: [(windowSize: CGSize, browseWidth: CGFloat, readerSize: CGSize)] = [
            (CGSize(width: 960, height: 720), 400, CGSize(width: 960, height: 720)),
            (CGSize(width: 1100, height: 720), 331, CGSize(width: 760, height: 720)),
            (CGSize(width: 1180, height: 860), 400, CGSize(width: 771, height: 860)),
        ]

        for (index, testCase) in cases.enumerated() {
            let model = PresentationHarnessModel(selection: makeRequest(title: "Geometry \(index)"))
            let window = NSWindow(
                contentRect: NSRect(origin: .zero, size: testCase.windowSize),
                styleMask: [.borderless],
                backing: .buffered,
                defer: false
            )
            let host = NSHostingView(rootView: PresentationHarnessView(model: model))
            window.contentView = host
            host.frame = NSRect(origin: .zero, size: testCase.windowSize)
            host.layoutSubtreeIfNeeded()
            try await Task.sleep(for: .milliseconds(420))
            host.layoutSubtreeIfNeeded()

            XCTAssertEqual(model.browseSize.width, testCase.browseWidth, accuracy: 1)
            XCTAssertEqual(model.readerSize.width, testCase.readerSize.width, accuracy: 1)
            XCTAssertEqual(model.readerSize.height, testCase.readerSize.height, accuracy: 1)
            window.contentView = nil
        }
    }

    func testListWidthLeavesTheReaderAtLeastTheMinimumPanelWidth() {
        for windowWidth in [1_100.0, 1_100.5, 1_180.0, 1_249.0, 1_440.0] {
            let listWidth = DashboardReaderLayout.listWidth(
                windowWidth: windowWidth,
                requested: 480,
                isWide: true
            )
            let frame = DashboardReaderLayout.readerFrame(
                for: CGSize(width: windowWidth, height: 800),
                isWide: true,
                listWidth: listWidth
            )
            XCTAssertGreaterThanOrEqual(
                frame.width,
                DashboardReaderLayout.minReaderWidth - 0.5,
                "window \(windowWidth)"
            )
            XCTAssertLessThanOrEqual(listWidth, DashboardReaderLayout.maxListWidth)
            XCTAssertGreaterThanOrEqual(listWidth, DashboardReaderLayout.minListWidth)
        }

        XCTAssertEqual(
            DashboardReaderLayout.listWidth(windowWidth: 1_100, requested: 480, isWide: true),
            331,
            accuracy: 0.5
        )
        XCTAssertEqual(
            DashboardReaderLayout.listWidth(windowWidth: 1_249, requested: 480, isWide: true),
            480,
            accuracy: 0.5
        )
        XCTAssertEqual(
            DashboardReaderLayout.listWidth(windowWidth: 960, requested: 400, isWide: false),
            400,
            accuracy: 0.5,
            "A compact reader covers the window; the hidden list keeps its own width"
        )

        let directFrame = DashboardReaderLayout.readerFrame(
            for: CGSize(width: 1_100, height: 720),
            isWide: true,
            listWidth: 480
        )
        XCTAssertEqual(
            directFrame.width,
            DashboardReaderLayout.minReaderWidth,
            accuracy: 0.5,
            "The frame itself must enforce the reader floor, not only the drag handle"
        )
    }

    func testPresentedReaderTracksWindowResize() async throws {
        let model = PresentationHarnessModel(selection: makeRequest(title: "Resize fixture"))
        let initialSize = CGSize(width: 960, height: 720)
        let window = NSWindow(
            contentRect: NSRect(origin: .zero, size: initialSize),
            styleMask: [.borderless],
            backing: .buffered,
            defer: false
        )
        let host = NSHostingView(rootView: PresentationHarnessView(model: model))
        window.contentView = host
        host.frame = NSRect(origin: .zero, size: initialSize)
        host.layoutSubtreeIfNeeded()
        try await Task.sleep(for: .milliseconds(420))
        XCTAssertEqual(model.readerSize.width, 960, accuracy: 1)

        let resized = CGSize(width: 1180, height: 860)
        host.frame = NSRect(origin: .zero, size: resized)
        host.layoutSubtreeIfNeeded()
        try await Task.sleep(for: .milliseconds(40))
        host.layoutSubtreeIfNeeded()

        XCTAssertEqual(model.readerSize.width, 771, accuracy: 1)
        XCTAssertEqual(model.readerSize.height, 860, accuracy: 1)
        window.contentView = nil
    }

    func testDismissalSettleUsesAnimationTransaction() async throws {
        let model = PresentationHarnessModel(selection: makeRequest(title: "Dismissal layout fixture"))
        let size = CGSize(width: 960, height: 720)
        let window = NSWindow(
            contentRect: NSRect(origin: .zero, size: size),
            styleMask: [.borderless],
            backing: .buffered,
            defer: false
        )
        let host = NSHostingView(rootView: PresentationHarnessView(model: model))
        window.contentView = host
        host.frame = NSRect(origin: .zero, size: size)
        host.layoutSubtreeIfNeeded()

        let openDeadline = ContinuousClock.now.advanced(by: .seconds(2))
        while !model.presentationState.readerVisible, ContinuousClock.now < openDeadline {
            try await Task.sleep(for: .milliseconds(10))
            host.layoutSubtreeIfNeeded()
        }
        XCTAssertTrue(model.presentationState.readerVisible)
        XCTAssertEqual(model.browseSize.width, 400, accuracy: 1)

        model.selection = nil
        let dismissalDeadline = ContinuousClock.now.advanced(by: .seconds(2))
        while model.presentationState.phase != .idle, ContinuousClock.now < dismissalDeadline {
            try await Task.sleep(for: .milliseconds(10))
            host.layoutSubtreeIfNeeded()
        }
        XCTAssertEqual(model.presentationState.phase, .idle)
        XCTAssertEqual(model.lastDismissalTransactionHasAnimation, true)

        try await Task.sleep(for: .milliseconds(400))
        host.layoutSubtreeIfNeeded()
        XCTAssertEqual(model.browseSize.width, size.width, accuracy: 1)
        window.contentView = nil
    }

    func testReaderShellWritesInspectableSwiftUISnapshots() async throws {
        let variants: [(
            name: String,
            size: CGSize,
            isRetro: Bool,
            colorScheme: ColorScheme,
            isEnglish: Bool,
            reduceMotion: Bool,
            origin: ReaderTransitionOrigin?
        )] = [
            ("shell-compact-960-modern-light-zh", CGSize(width: 960, height: 720), false, .light, false, false, nil),
            ("shell-split-1100-modern-dark-en", CGSize(width: 1100, height: 720), false, .dark, true, false, makeOrigin(title: "Synthetic hero title")),
            ("shell-wide-1180-retro-light-zh", CGSize(width: 1180, height: 860), true, .light, false, false, nil),
            ("shell-reduce-motion-1180-modern-light-en", CGSize(width: 1180, height: 860), false, .light, true, true, makeOrigin(title: "Must not travel")),
        ]

        for variant in variants {
            let title = variant.isEnglish ? "A synthetic article fixture" : "合成阅读器测试文章标题"
            let model = PresentationHarnessModel(selection: makeRequest(title: title))
            let root = PresentationHarnessView(
                model: model,
                isRetro: variant.isRetro,
                colorScheme: variant.colorScheme,
                isEnglish: variant.isEnglish,
                reduceMotion: variant.reduceMotion,
                transitionOrigin: variant.origin
            )
            let window = NSWindow(
                contentRect: NSRect(origin: .zero, size: variant.size),
                styleMask: [.borderless],
                backing: .buffered,
                defer: false
            )
            let host = NSHostingView(rootView: root)
            window.contentView = host
            host.frame = NSRect(origin: .zero, size: variant.size)
            host.layoutSubtreeIfNeeded()
            try await Task.sleep(for: .milliseconds(30))
            host.layoutSubtreeIfNeeded()
            let opening = try snapshot(host: host, size: variant.size)
            try await Task.sleep(for: .milliseconds(420))
            host.layoutSubtreeIfNeeded()
            XCTAssertEqual(model.presentationState.phase, .presented)
            XCTAssertTrue(model.presentationState.readerVisible)
            if variant.reduceMotion {
                XCTAssertNil(model.presentationState.hero)
            }
            let settled = try snapshot(host: host, size: variant.size)

            model.selection = nil
            try await Task.sleep(for: .milliseconds(80))
            host.layoutSubtreeIfNeeded()
            XCTAssertEqual(model.presentationState.phase, .dismissing)
            let dismissing = try snapshot(host: host, size: variant.size)

            try await Task.sleep(for: .milliseconds(350))
            host.layoutSubtreeIfNeeded()
            XCTAssertEqual(model.presentationState.phase, .idle)
            let idle = try snapshot(host: host, size: variant.size)

            let output = URL(fileURLWithPath: FileManager.default.currentDirectoryPath)
                .appendingPathComponent(".build/dashboard-reader-ui-validation")
            try FileManager.default.createDirectory(at: output, withIntermediateDirectories: true)
            try opening.write(to: output.appendingPathComponent("\(variant.name)-opening.png"))
            try settled.write(to: output.appendingPathComponent("\(variant.name)-settled.png"))
            try dismissing.write(to: output.appendingPathComponent("\(variant.name)-dismissing.png"))
            try idle.write(to: output.appendingPathComponent("\(variant.name)-idle.png"))
            XCTAssertGreaterThan(settled.count, 2_000, "Unexpectedly empty render: \(variant.name)")
            window.contentView = nil
        }
    }

    func testReaderHeroIsExcludedFromAccessibilityTree() throws {
        let state = ReaderHeroState(
            origin: CGRect(x: 20, y: 40, width: 220, height: 130),
            target: CGRect(x: 400, y: 20, width: 480, height: 640),
            title: "Decorative hero fixture title",
            host: "example.invalid",
            isRetro: false
        )
        let size = CGSize(width: 900, height: 700)
        let view = ReaderHeroOverlay(state: state, onFinished: {})
            .frame(width: size.width, height: size.height, alignment: .topLeading)
        let host = NSHostingView(rootView: view)
        let window = NSWindow(
            contentRect: NSRect(origin: .zero, size: size),
            styleMask: [.borderless],
            backing: .buffered,
            defer: false
        )
        window.contentView = host
        host.frame = NSRect(origin: .zero, size: size)
        host.layoutSubtreeIfNeeded()

        let labels = accessibilityLabels(in: host)
        guard !labels.isEmpty else {
            window.contentView = nil
            throw XCTSkip("NSHostingView did not expose an accessibility tree while off-screen")
        }

        XCTAssertFalse(
            labels.contains { $0.contains("Decorative hero fixture title") },
            "The decorative reader hero should not be announced by VoiceOver"
        )
        window.contentView = nil
    }

    func testReaderHeroCardRendersAtOriginAndDestinationSizes() throws {
        let variants: [(String, Bool, ColorScheme, CGSize)] = [
            ("hero-origin-modern-light", false, .light, CGSize(width: 220, height: 130)),
            ("hero-destination-modern-dark", false, .dark, CGSize(width: 640, height: 700)),
            ("hero-destination-retro-light", true, .light, CGSize(width: 640, height: 700)),
        ]

        for (name, isRetro, colorScheme, size) in variants {
            let view = ZStack {
                Color(nsColor: .windowBackgroundColor)
                ReaderHeroCard(
                    title: "A synthetic article title for the reader transition",
                    host: "example.invalid",
                    isRetro: isRetro,
                    cornerRadius: 14
                )
            }
            .frame(width: size.width, height: size.height, alignment: .topLeading)
            .preferredColorScheme(colorScheme)

            let host = NSHostingView(rootView: view)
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
            XCTAssertGreaterThan(data.count, 2_000, "Unexpectedly empty render: \(name)")

            let output = URL(fileURLWithPath: FileManager.default.currentDirectoryPath)
                .appendingPathComponent(".build/dashboard-reader-ui-validation")
            try FileManager.default.createDirectory(at: output, withIntermediateDirectories: true)
            try data.write(to: output.appendingPathComponent("\(name).png"))
            window.contentView = nil
        }
    }

    func testDismissalLeavesReaderColumnAsSoonAsExitStarts() async throws {
        let state = DashboardReaderPresentationState()
        state.present(
            request: makeRequest(title: "Dismissal column fixture"),
            size: CGSize(width: 960, height: 720),
            isWide: false,
            listWidth: 400,
            reduceMotion: false,
            isRetro: false,
            origin: nil
        )
        let visibleDeadline = ContinuousClock.now.advanced(by: .seconds(1))
        while !state.readerVisible, ContinuousClock.now < visibleDeadline {
            try await Task.sleep(for: .milliseconds(10))
        }
        XCTAssertTrue(state.readerVisible)
        XCTAssertTrue(state.isBrowseCompact)

        state.dismiss(reduceMotion: false)

        XCTAssertFalse(state.readerVisible)
        XCTAssertFalse(
            state.isBrowseCompact,
            "The list must leave the reader column as soon as the reader starts leaving; otherwise it is still narrow after the reader has faded out."
        )

        // The dismissal settles after a 300 ms internal delay. Wait for the
        // state, not the clock: CI scheduling can easily overshoot a fixed
        // 340 ms sleep even when the production code is correct.
        let idleDeadline = ContinuousClock.now.advanced(by: .seconds(2))
        while state.phase != .idle, ContinuousClock.now < idleDeadline {
            try await Task.sleep(for: .milliseconds(10))
        }
        XCTAssertEqual(state.phase, .idle)
        XCTAssertFalse(state.isBrowseCompact)
    }

    func testDismissalRestoresBrowseWidthBeforeReaderFadeFinishes() async throws {
        for size in [
            CGSize(width: 960, height: 720),
            CGSize(width: 1099, height: 720),
            CGSize(width: 1100, height: 720),
            CGSize(width: 1180, height: 860),
        ] {
            let model = PresentationHarnessModel(selection: makeRequest(title: "Dismissal width fixture"))
            let window = NSWindow(
                contentRect: NSRect(origin: .zero, size: size),
                styleMask: [.borderless],
                backing: .buffered,
                defer: false
            )
            let host = NSHostingView(rootView: PresentationHarnessView(model: model))
            window.contentView = host
            host.frame = NSRect(origin: .zero, size: size)
            host.layoutSubtreeIfNeeded()

            let openDeadline = ContinuousClock.now.advanced(by: .seconds(2))
            while !model.presentationState.readerVisible, ContinuousClock.now < openDeadline {
                try await Task.sleep(for: .milliseconds(10))
                host.layoutSubtreeIfNeeded()
            }
            XCTAssertEqual(
                model.browseSize.width,
                DashboardReaderLayout.listWidth(
                    windowWidth: size.width,
                    requested: 400,
                    isWide: size.width >= 1_100
                ),
                accuracy: 1
            )

            model.selection = nil
            let dismissalDeadline = ContinuousClock.now.advanced(by: .seconds(1))
            while (model.presentationState.phase != .dismissing || model.readerVisibilityAnimations.count < 2),
                  ContinuousClock.now < dismissalDeadline {
                try await Task.sleep(for: .milliseconds(10))
                host.layoutSubtreeIfNeeded()
            }
            XCTAssertEqual(model.presentationState.phase, .dismissing)
            XCTAssertEqual(model.browseSize.width, size.width, accuracy: 1)
            XCTAssertEqual(model.lastContext?.isReaderCompact, false)
            XCTAssertEqual(model.browseCompactionAnimations, [false, false])
            XCTAssertEqual(model.readerVisibilityAnimations, [true, true])
            // Exposure gating keeps treating the list as obscured while the
            // reader surface fades out.
            XCTAssertEqual(model.lastContext?.listObscured, size.width < 1100)
            window.contentView = nil
        }
    }

    func testReduceMotionDismissalRestoresBrowseWidthDuringCrossfade() async throws {
        let model = PresentationHarnessModel(selection: makeRequest(title: "Reduced motion dismissal fixture"))
        let size = CGSize(width: 960, height: 720)
        let window = NSWindow(
            contentRect: NSRect(origin: .zero, size: size),
            styleMask: [.borderless],
            backing: .buffered,
            defer: false
        )
        let host = NSHostingView(rootView: PresentationHarnessView(model: model, reduceMotion: true))
        window.contentView = host
        host.frame = NSRect(origin: .zero, size: size)
        host.layoutSubtreeIfNeeded()

        let openDeadline = ContinuousClock.now.advanced(by: .seconds(2))
        while !model.presentationState.readerVisible, ContinuousClock.now < openDeadline {
            try await Task.sleep(for: .milliseconds(10))
            host.layoutSubtreeIfNeeded()
        }

        model.selection = nil
        let dismissalDeadline = ContinuousClock.now.advanced(by: .seconds(1))
        while (model.presentationState.phase != .dismissing || model.readerVisibilityAnimations.count < 2),
              ContinuousClock.now < dismissalDeadline {
            try await Task.sleep(for: .milliseconds(10))
            host.layoutSubtreeIfNeeded()
        }

        XCTAssertEqual(model.presentationState.phase, .dismissing)
        XCTAssertEqual(model.browseSize.width, size.width, accuracy: 1)
        XCTAssertEqual(model.browseCompactionAnimations, [false, false])
        XCTAssertEqual(model.readerVisibilityAnimations, [true, true])
        window.contentView = nil
    }

    func testBrowseWidthCommitsStayDiscreteOnOpenDismissalAndInterruptedReopen() async throws {
        let model = PresentationHarnessModel(selection: makeRequest(title: "First reader fixture"))
        let size = CGSize(width: 960, height: 720)
        let window = NSWindow(
            contentRect: NSRect(origin: .zero, size: size),
            styleMask: [.borderless],
            backing: .buffered,
            defer: false
        )
        let host = NSHostingView(rootView: PresentationHarnessView(model: model))
        window.contentView = host
        host.frame = NSRect(origin: .zero, size: size)
        host.layoutSubtreeIfNeeded()

        let openDeadline = ContinuousClock.now.advanced(by: .seconds(2))
        while !model.presentationState.readerVisible, ContinuousClock.now < openDeadline {
            try await Task.sleep(for: .milliseconds(10))
            host.layoutSubtreeIfNeeded()
        }
        XCTAssertEqual(model.browseCompactionAnimations, [false], "Initial opening must keep its single-frame width commit")
        XCTAssertEqual(model.readerVisibilityAnimations, [true])

        model.selection = nil
        let dismissalDeadline = ContinuousClock.now.advanced(by: .seconds(1))
        while (model.presentationState.phase != .dismissing || model.readerVisibilityAnimations.count < 2),
              ContinuousClock.now < dismissalDeadline {
            try await Task.sleep(for: .milliseconds(10))
            host.layoutSubtreeIfNeeded()
        }
        XCTAssertEqual(model.presentationState.phase, .dismissing)
        XCTAssertEqual(model.readerVisibilityAnimations, [true, true])

        let replacementRequest = makeRequest(title: "Replacement reader fixture")
        model.selection = replacementRequest
        let reopeningDeadline = ContinuousClock.now.advanced(by: .seconds(1))
        while (
            !model.presentationState.readerVisible
                || model.presentationState.displayedRequest?.id != replacementRequest.id
                || model.browseCompactionAnimations.count < 3
                || model.readerVisibilityAnimations.count < 3
        ), ContinuousClock.now < reopeningDeadline {
            try await Task.sleep(for: .milliseconds(10))
            host.layoutSubtreeIfNeeded()
        }

        XCTAssertEqual(model.presentationState.phase, .presented)
        XCTAssertEqual(model.selection?.id, replacementRequest.id)
        XCTAssertEqual(model.presentationState.displayedRequest?.id, replacementRequest.id)
        XCTAssertEqual(model.browseSize.width, 400, accuracy: 1)
        XCTAssertEqual(
            model.browseCompactionAnimations,
            [false, false, false],
            "Browse width changes must remain discrete; animate only the reader surface, not the entire list subtree"
        )
        XCTAssertEqual(model.readerVisibilityAnimations, [true, true, true])
        window.contentView = nil
    }

    private func accessibilityLabels(in element: any NSAccessibilityProtocol, depth: Int = 0) -> [String] {
        guard depth < 12 else { return [] }

        var labels: [String] = []
        if let label = element.accessibilityLabel() {
            labels.append(label)
        }

        for child in element.accessibilityChildren() ?? [] {
            guard let child = child as? any NSAccessibilityProtocol else { continue }
            labels.append(contentsOf: accessibilityLabels(in: child, depth: depth + 1))
        }
        return labels
    }

    private func makeRequest(title: String) -> NewsReaderRequest {
        NewsReaderRequest(
            url: "https://example.invalid/article",
            title: title,
            item: nil,
            surface: "visual-test",
            contextID: nil,
            consentEpoch: UUID(),
            privateSession: true
        )
    }

    private func makeOrigin(title: String) -> ReaderTransitionOrigin {
        ReaderTransitionOrigin(frame: CGRect(x: 20, y: 40, width: 220, height: 130), title: title)
    }

    private func snapshot(host: NSHostingView<some View>, size: CGSize) throws -> Data {
        let bounds = NSRect(origin: .zero, size: size)
        host.frame = bounds
        host.layoutSubtreeIfNeeded()
        let bitmap = try XCTUnwrap(host.bitmapImageRepForCachingDisplay(in: bounds))
        host.cacheDisplay(in: bounds, to: bitmap)
        return try XCTUnwrap(bitmap.representation(using: .png, properties: [:]))
    }
}

@MainActor
@Observable
private final class PresentationHarnessModel {
    var selection: NewsReaderRequest?
    var listWidth: CGFloat = 400
    var browseSize: CGSize = .zero
    var readerSize: CGSize = .zero
    var lastContext: DashboardReaderPresentationContext?
    var lastReaderVisible = false
    var lastDismissalTransactionHasAnimation: Bool?
    var browseCompactionAnimations: [Bool] = []
    var readerVisibilityAnimations: [Bool] = []
    let presentationState = DashboardReaderPresentationState()

    init(selection: NewsReaderRequest? = nil) {
        self.selection = selection
    }
}

@MainActor
private struct ReaderAnimationTransactionProbe: NSViewRepresentable {
    let phase: ReaderPresentationPhase
    let onPhaseChange: (ReaderPresentationPhase, ReaderPresentationPhase, Bool) -> Void

    func makeNSView(context: Context) -> NSView {
        NSView(frame: .zero)
    }

    func updateNSView(_ nsView: NSView, context: Context) {
        if let oldPhase = context.coordinator.previousPhase,
           oldPhase == .dismissing,
           phase == .idle {
            onPhaseChange(oldPhase, phase, context.transaction.animation != nil)
        }
        context.coordinator.previousPhase = phase
    }

    func makeCoordinator() -> Coordinator {
        Coordinator()
    }

    @MainActor
    final class Coordinator {
        var previousPhase: ReaderPresentationPhase?
    }
}

@MainActor
private struct BrowseWidthAnimationTransactionProbe: NSViewRepresentable {
    let isCompact: Bool
    let onChange: (Bool, Bool, Bool) -> Void

    func makeNSView(context: Context) -> NSView {
        NSView(frame: .zero)
    }

    func updateNSView(_ nsView: NSView, context: Context) {
        if let oldValue = context.coordinator.previousValue, oldValue != isCompact {
            onChange(oldValue, isCompact, context.transaction.animation != nil)
        }
        context.coordinator.previousValue = isCompact
    }

    func makeCoordinator() -> Coordinator {
        Coordinator()
    }

    @MainActor
    final class Coordinator {
        var previousValue: Bool?
    }
}

@MainActor
private struct ReaderVisibilityAnimationTransactionProbe: NSViewRepresentable {
    let isVisible: Bool
    let onChange: (Bool) -> Void

    func makeNSView(context: Context) -> NSView {
        NSView(frame: .zero)
    }

    func updateNSView(_ nsView: NSView, context: Context) {
        if let oldValue = context.coordinator.previousValue, oldValue != isVisible {
            onChange(context.transaction.animation != nil)
        }
        context.coordinator.previousValue = isVisible
    }

    func makeCoordinator() -> Coordinator {
        Coordinator()
    }

    @MainActor
    final class Coordinator {
        var previousValue: Bool?
    }
}

@MainActor
private struct PresentationHarnessView: View {
    @Bindable var model: PresentationHarnessModel
    var isRetro = false
    var colorScheme: ColorScheme = .light
    var isEnglish = false
    var reduceMotion = false
    var transitionOrigin: ReaderTransitionOrigin?

    private var surfaceColor: Color {
        if isRetro { return Color(red: 0.94, green: 0.88, blue: 0.75) }
        if colorScheme == .dark { return Color(red: 0.12, green: 0.12, blue: 0.13) }
        return Color.white
    }

    var body: some View {
        ZStack {
            surfaceColor.ignoresSafeArea()
            DashboardReaderPresentation(
                selection: $model.selection,
                listWidth: $model.listWidth,
                isRetro: isRetro,
                reduceMotion: reduceMotion,
                transitionOriginProvider: { transitionOrigin },
                presentationState: model.presentationState
            ) { context in
                GeometryReader { proxy in
                    ZStack(alignment: .topLeading) {
                        context.isReaderCompact ? Color.blue : Color.gray
                        VStack(alignment: .leading) {
                            Text(verbatim: isEnglish ? "Synthetic browse pane" : "合成浏览列表")
                            Text(verbatim: "phase: \(String(describing: context.phase))")
                            Text(verbatim: "compact: \(context.isReaderCompact)")
                        }
                        .padding(12)
                    }
                    .onAppear {
                        model.browseSize = proxy.size
                        model.lastContext = context
                    }
                    .onChange(of: proxy.size) { _, size in model.browseSize = size }
                    .onChange(of: context) { _, value in model.lastContext = value }
                    .overlay {
                        BrowseWidthAnimationTransactionProbe(isCompact: context.isReaderCompact) { _, _, hasAnimation in
                            model.browseCompactionAnimations.append(hasAnimation)
                        }
                        .allowsHitTesting(false)

                        ReaderAnimationTransactionProbe(phase: context.phase) { oldPhase, newPhase, hasAnimation in
                            if oldPhase == .dismissing, newPhase == .idle {
                                model.lastDismissalTransactionHasAnimation = hasAnimation
                            }
                        }
                        .allowsHitTesting(false)
                    }
                }
            } readerContent: { request, visible in
                GeometryReader { proxy in
                    ZStack(alignment: .topLeading) {
                        Color.orange
                        VStack(alignment: .leading) {
                            Text(verbatim: isEnglish ? "Synthetic reader" : "合成阅读器")
                            Text(request.title)
                            Text(verbatim: "visible: \(visible)")
                        }
                        .padding(16)
                    }
                    .onAppear {
                        model.readerSize = proxy.size
                        model.lastReaderVisible = visible
                    }
                    .onChange(of: proxy.size) { _, size in model.readerSize = size }
                    .onChange(of: visible) { _, value in model.lastReaderVisible = value }
                    .overlay {
                        ReaderVisibilityAnimationTransactionProbe(isVisible: visible) { hasAnimation in
                            model.readerVisibilityAnimations.append(hasAnimation)
                        }
                        .allowsHitTesting(false)
                    }
                }
            }
        }
        .preferredColorScheme(colorScheme)
    }
}
