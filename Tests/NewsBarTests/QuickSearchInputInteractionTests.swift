import AppKit
import SwiftUI
import XCTest
@testable import NewsBar

/// Drives the real `NSSearchField` inside the reader rail: first responder,
/// click-to-focus, committed text, and marked-text (IME) composition.
///
/// These are process-level CLI tests (`swift test --filter
/// QuickSearchInputInteraction`). They do not need the installed app and never
/// touch the network or user data.
@MainActor
final class QuickSearchInputInteractionTests: XCTestCase {
    private final class Probe {
        var closes = 0
    }

    private struct Harness {
        let window: NSWindow
        let host: NSHostingView<AnyView>
        let model: QuickSearchModel
        let probe: Probe
    }

    // MARK: - Harness

    private func makeHarness(language: AppLanguage = .zh, railWidth: CGFloat = 360) -> Harness? {
        let settings = AppSettings()
        settings.appTheme = .modern
        let auxiliary = ReaderAuxiliaryModel()
        auxiliary.open(.search)
        let model = QuickSearchModel()
        let probe = Probe()
        let rail = ReaderAuxiliaryRail(
            auxiliary: auxiliary,
            searchModel: AISearchPanelModel(privacyAcknowledged: false),
            quickSearchModel: model,
            autoSearchModel: ReaderAutoSearchSessionModel(),
            archiveController: AISearchArchiveController(),
            activeNewsItems: [],
            readingHistory: [],
            pageContext: PageSummaryPanelContext(
                title: "NewsBar search input test",
                url: "https://example.com/story",
                isPrivate: false,
                language: language
            ),
            language: language,
            isActiveTab: true,
            onOpenResult: { _ in },
            onOpenSource: { _ in },
            onConfigureAI: {},
            onClose: { probe.closes += 1 },
            onOpenCitation: { _ in },
            onSwitchToReaderMode: {},
            width: railWidth
        )
        .environment(settings)
        .environment(\.newsBarTheme, AppTheme.modern)
        .frame(width: railWidth, height: 520)

        let host = NSHostingView(rootView: AnyView(ZStack {
            Color(nsColor: .windowBackgroundColor)
            rail
        }))
        let window = NSWindow(
            contentRect: NSRect(x: 0, y: 0, width: railWidth, height: 520),
            styleMask: [.borderless],
            backing: .buffered,
            defer: false
        )
        window.contentView = host
        host.frame = NSRect(x: 0, y: 0, width: railWidth, height: 520)
        pump(0.3)
        guard searchField(in: host) != nil else { return nil }
        return Harness(window: window, host: host, model: model, probe: probe)
    }

    private func hostRect(_ rect: NSRect, from view: NSView, in host: NSView) -> NSRect {
        let windowRect = view.convert(rect, to: nil)
        return host.convert(windowRect, from: nil)
    }

    private func pump(_ seconds: TimeInterval) {
        let deadline = Date().addingTimeInterval(seconds)
        while Date() < deadline {
            RunLoop.current.run(mode: .default, before: Date().addingTimeInterval(0.01))
        }
    }

    private func searchField(in root: NSView) -> NSSearchField? {
        if let field = root as? NSSearchField { return field }
        for subview in root.subviews {
            if let found = searchField(in: subview) { return found }
        }
        return nil
    }

    private func focus(_ harness: Harness) throws -> NSSearchField {
        let field = try XCTUnwrap(searchField(in: harness.host), "the rail must host a search field")
        XCTAssertTrue(field.isEditable, "the search field must be editable")
        XCTAssertTrue(field.isEnabled, "the search field must be enabled")
        XCTAssertTrue(
            harness.window.makeFirstResponder(field),
            "makeFirstResponder(field) must succeed"
        )
        pump(0.2)
        let editor = try XCTUnwrap(
            field.currentEditor() as? NSTextView,
            "an editable NSSearchField must own a field editor once focused"
        )
        XCTAssertTrue(
            harness.window.firstResponder === editor,
            "the field editor must be the window's first responder"
        )
        return field
    }

    private func editor(of field: NSSearchField) throws -> NSTextView {
        try XCTUnwrap(field.currentEditor() as? NSTextView)
    }

    // MARK: - Basics

    func testFieldAcceptsFirstResponder() throws {
        let harness = try XCTUnwrap(makeHarness(), "rail harness must mount")
        _ = try focus(harness)
    }

    func testCommittedTextReachesTheModel() throws {
        let harness = try XCTUnwrap(makeHarness())
        let field = try focus(harness)
        try editor(of: field).insertText("hello", replacementRange: NSRange(location: NSNotFound, length: 0))
        pump(0.2)
        XCTAssertEqual(harness.model.query, "hello")
    }

    func testCommittedChineseTextReachesTheModel() throws {
        let harness = try XCTUnwrap(makeHarness())
        let field = try focus(harness)
        try editor(of: field).insertText("苹果", replacementRange: NSRange(location: NSNotFound, length: 0))
        pump(0.2)
        XCTAssertEqual(harness.model.query, "苹果")
    }

    // MARK: - IME

    /// Marked text belongs to the input method until it is committed. Nothing
    /// about the composition may leak into the query model, or the next
    /// `updateNSView` writes the pinyin back over the user's candidates.
    func testMarkedTextNeverReachesTheModel() throws {
        let harness = try XCTUnwrap(makeHarness())
        let field = try focus(harness)
        let editor = try editor(of: field)

        editor.setMarkedText(
            "pingguo",
            selectedRange: NSRange(location: 7, length: 0),
            replacementRange: NSRange(location: NSNotFound, length: 0)
        )
        pump(0.2)

        XCTAssertTrue(editor.hasMarkedText(), "the composition must stay marked")
        XCTAssertNotEqual(
            harness.model.query,
            "pingguo",
            "composing pinyin must not reach the query model"
        )

        // `sendsSearchStringImmediately` makes the field fire its action while
        // typing. That action must not flush the composition either.
        _ = field.sendAction(field.action, to: field.target)
        pump(0.2)

        XCTAssertTrue(
            editor.hasMarkedText(),
            "the search field action must not end the composition"
        )
        XCTAssertNotEqual(
            harness.model.query,
            "pingguo",
            "the search field action must not write pinyin into the query"
        )

        editor.insertText("苹果", replacementRange: NSRange(location: NSNotFound, length: 0))
        pump(0.2)

        XCTAssertFalse(editor.hasMarkedText(), "committing must clear the marked text")
        XCTAssertEqual(harness.model.query, "苹果")
    }

    /// Ending editing in the middle of a composition (window switch, clicking
    /// a result, tab change) must not turn the pinyin into the query.
    func testEndingEditingMidCompositionDoesNotCommitPinyin() throws {
        let harness = try XCTUnwrap(makeHarness())
        let field = try focus(harness)
        let editor = try editor(of: field)

        editor.setMarkedText(
            "pingguo",
            selectedRange: NSRange(location: 7, length: 0),
            replacementRange: NSRange(location: NSNotFound, length: 0)
        )
        pump(0.2)
        XCTAssertTrue(editor.hasMarkedText())

        field.abortEditing()
        pump(0.2)

        XCTAssertNotEqual(
            harness.model.query,
            "pingguo",
            "aborting the field editor must not commit pinyin"
        )
    }

    // MARK: - Field / clear / submit geometry

    /// The native field owns exactly the net width minus the adjacent submit
    /// hit frame, trailing inset and gap. The native cancel button and the
    /// field editor stay inside that field, so nothing sits over the clear
    /// control or steals its clicks.
    func testFieldClearAndSubmitHitAreasDoNotOverlapAtBothRailWidths() throws {
        for railWidth in [CGFloat(340), CGFloat(360)] {
            let harness = try XCTUnwrap(makeHarness(railWidth: railWidth), "\(railWidth) rail harness must mount")
            let field = try focus(harness)
            try editor(of: field).insertText("hello", replacementRange: NSRange(location: NSNotFound, length: 0))
            pump(0.2)
            harness.host.layoutSubtreeIfNeeded()

            let submit = ReaderSearchMetrics.submitRect(railWidth: railWidth)
            XCTAssertEqual(submit.size, CGSize(width: 30, height: 30), "\(railWidth)")
            XCTAssertEqual(submit.origin.x, railWidth - 16 - 3 - 30, accuracy: 0.01, "\(railWidth)")

            let fieldRect = hostRect(field.bounds, from: field, in: harness.host)
            XCTAssertEqual(fieldRect.minX, ReaderSearchMetrics.horizontalInset, accuracy: 1.0, "\(railWidth)")
            XCTAssertEqual(
                fieldRect.width,
                ReaderSearchMetrics.searchFieldInputWidth(railWidth: railWidth),
                accuracy: 1.0,
                "\(railWidth) field must not reserve the submit width twice"
            )
            XCTAssertLessThanOrEqual(
                fieldRect.maxX,
                submit.minX - ReaderSearchMetrics.searchFieldControlGap + 0.5,
                "\(railWidth) submit must stay adjacent, not overlap the field"
            )

            let cancelRect = hostRect(field.cancelButtonBounds, from: field, in: harness.host)
            XCTAssertGreaterThan(cancelRect.width, 0, "\(railWidth) native clear must have a hit area")
            XCTAssertGreaterThanOrEqual(cancelRect.minX, fieldRect.minX - 0.5, "\(railWidth)")
            XCTAssertLessThanOrEqual(
                cancelRect.maxX,
                submit.minX,
                "\(railWidth) native clear must not overlap the submit hit frame"
            )

            let editorRect = hostRect(try editor(of: field).bounds, from: try editor(of: field), in: harness.host)
            XCTAssertLessThanOrEqual(
                editorRect.maxX,
                submit.minX + 0.5,
                "\(railWidth) field editor must not extend under the submit control"
            )
            XCTAssertEqual(field.focusRingType, .none, "\(railWidth) the shell owns the focus ring")
        }
    }

    // MARK: - Click target

    /// A real click can only start editing in a key window, and this process
    /// owns no window-server session. What must still hold is that nothing
    /// (glow, gradient mask, search button) sits above the field: every point
    /// across its centre row must hit-test to the field itself.
    func testSearchFieldOwnsItsClickTarget() throws {
        let harness = try XCTUnwrap(makeHarness())
        let field = try XCTUnwrap(searchField(in: harness.host))
        harness.host.layoutSubtreeIfNeeded()

        for fraction in [0.15, 0.5, 0.85] {
            let point = field.convert(
                NSPoint(x: field.bounds.width * fraction, y: field.bounds.midY),
                to: nil
            )
            let hit = harness.host.hitTest(point)
            let editor = field.currentEditor()
            let reachesField = hit === field
                || (editor != nil && hit === editor)
                || (hit?.isDescendant(of: field) ?? false)
            XCTAssertTrue(
                reachesField,
                "point \(fraction) across the field must reach the field or its editor, got \(String(describing: hit))"
            )
        }
    }

    // MARK: - Native text / icon / clear regions

    /// The native cell draws the magnifier and clear button and places the
    /// field editor from the same three rectangles. Short committed text,
    /// the first-character caret, marked IME text, long horizontal scrolling
    /// and the blurred field must all stay between the icon and clear button.
    func testNativeSearchRegionsKeepFirstCharacterCursorMarkedTextAndBlurSeparated() throws {
        for railWidth in [CGFloat(340), CGFloat(360)] {
            let harness = try XCTUnwrap(makeHarness(railWidth: railWidth))
            let field = try focus(harness)
            let cell = try XCTUnwrap(field.cell as? NSSearchFieldCell)
            let bounds = field.bounds
            let icon = field.searchButtonBounds
            let text = field.searchTextBounds
            let clear = field.cancelButtonBounds

            XCTAssertEqual(cell.searchButtonRect(forBounds: bounds), icon, "\(railWidth)")
            XCTAssertEqual(cell.searchTextRect(forBounds: bounds), text, "\(railWidth)")
            XCTAssertEqual(cell.cancelButtonRect(forBounds: bounds), clear, "\(railWidth)")

            let leadingInset = icon.minX - bounds.minX
            XCTAssertGreaterThanOrEqual(leadingInset, 6.0, "\(railWidth)")
            XCTAssertLessThanOrEqual(leadingInset, 8.0, "\(railWidth)")
            XCTAssertGreaterThanOrEqual(text.minX, icon.maxX + 5.0, "\(railWidth)")
            XCTAssertGreaterThanOrEqual(clear.minX - text.maxX, 5.0, "\(railWidth)")
            XCTAssertGreaterThan(text.width, 150, "\(railWidth)")
            XCTAssertLessThanOrEqual(clear.maxX, bounds.maxX + 0.01, "\(railWidth)")

            // Empty/resting placeholder uses the same protected text lane.
            XCTAssertEqual(field.searchTextBounds, text, "\(railWidth)")
            XCTAssertTrue(field.stringValue.isEmpty, "\(railWidth)")
            XCTAssertFalse((field.placeholderString ?? "").isEmpty, "\(railWidth)")

            let initialEditor = try self.editor(of: field)
            initialEditor.insertText("apple 智能", replacementRange: NSRange(location: NSNotFound, length: 0))
            pump(0.2)
            let activeEditor = try self.editor(of: field)
            XCTAssertEqual(activeEditor.string, "apple 智能", "\(railWidth)")
            let fieldTextRect = hostRect(text, from: field, in: harness.host)
            let fieldIconRect = hostRect(icon, from: field, in: harness.host)
            let fieldClearRect = hostRect(clear, from: field, in: harness.host)

            func rangeRect(_ range: NSRange) -> NSRect {
                let screen = activeEditor.firstRect(
                    forCharacterRange: range,
                    actualRange: nil
                )
                return harness.host.convert(
                    harness.window.convertFromScreen(screen),
                    from: nil
                )
            }

            let visibleRect = hostRect(
                activeEditor.visibleRect,
                from: activeEditor,
                in: harness.host
            )
            XCTAssertGreaterThanOrEqual(visibleRect.minX, fieldTextRect.minX - 1.0, "\(railWidth)")
            XCTAssertLessThanOrEqual(visibleRect.maxX, fieldClearRect.minX + 1.0, "\(railWidth)")
            XCTAssertGreaterThanOrEqual(visibleRect.minX, fieldIconRect.maxX + 1.0, "\(railWidth)")
            XCTAssertLessThanOrEqual(visibleRect.maxX, fieldClearRect.minX - 1.0, "\(railWidth)")

            activeEditor.setSelectedRange(NSRange(location: 0, length: 0))
            pump(0.05)
            let firstCharHost = rangeRect(NSRange(location: 0, length: 1))
            XCTAssertGreaterThanOrEqual(firstCharHost.minX, fieldIconRect.maxX + 4.0, "\(railWidth) first char")
            XCTAssertLessThanOrEqual(firstCharHost.maxX, fieldClearRect.minX - 4.0, "\(railWidth) first char")
            let firstCaretHost = rangeRect(NSRange(location: 0, length: 0))
            XCTAssertGreaterThanOrEqual(firstCaretHost.minX, fieldIconRect.maxX + 4.0, "\(railWidth) first caret")
            XCTAssertLessThanOrEqual(firstCaretHost.minX, fieldClearRect.minX - 4.0, "\(railWidth) first caret")

            activeEditor.setMarkedText(
                "pingguo",
                selectedRange: NSRange(location: 7, length: 0),
                replacementRange: NSRange(location: NSNotFound, length: 0)
            )
            pump(0.1)
            XCTAssertTrue(activeEditor.hasMarkedText(), "\(railWidth)")
            XCTAssertEqual(field.searchTextBounds, text, "\(railWidth)")
            let markedRange = activeEditor.markedRange()
            XCTAssertGreaterThan(markedRange.length, 0, "\(railWidth) marked range")
            let markedRect = rangeRect(markedRange)
            XCTAssertGreaterThanOrEqual(markedRect.minX, fieldIconRect.maxX + 4.0, "\(railWidth) marked")
            XCTAssertLessThanOrEqual(markedRect.maxX, fieldClearRect.minX - 4.0, "\(railWidth) marked")
            let markedVisible = hostRect(
                activeEditor.visibleRect,
                from: activeEditor,
                in: harness.host
            )
            XCTAssertGreaterThanOrEqual(markedVisible.minX, fieldIconRect.maxX + 1.0, "\(railWidth)")
            XCTAssertLessThanOrEqual(markedVisible.maxX, fieldClearRect.minX - 1.0, "\(railWidth)")
            XCTAssertNotEqual(harness.model.query, "pingguo", "\(railWidth)")

            activeEditor.insertText("苹果", replacementRange: NSRange(location: NSNotFound, length: 0))
            pump(0.2)
            XCTAssertFalse(activeEditor.hasMarkedText(), "\(railWidth)")

            let long = "apple 智能 " + String(repeating: "长文本滚动 ", count: 40)
            activeEditor.insertText(long, replacementRange: NSRange(location: NSNotFound, length: 0))
            pump(0.2)
            let utf16Length = (activeEditor.string as NSString).length
            activeEditor.setSelectedRange(NSRange(location: utf16Length, length: 0))
            activeEditor.scrollRangeToVisible(NSRange(location: utf16Length, length: 0))
            pump(0.1)
            let scrolledVisible = hostRect(
                activeEditor.visibleRect,
                from: activeEditor,
                in: harness.host
            )
            XCTAssertGreaterThanOrEqual(scrolledVisible.minX, fieldTextRect.minX - 1.0, "\(railWidth)")
            XCTAssertLessThanOrEqual(scrolledVisible.maxX, fieldClearRect.minX + 1.0, "\(railWidth)")
            let lastChar = rangeRect(NSRange(location: max(0, utf16Length - 1), length: 1))
            XCTAssertGreaterThanOrEqual(lastChar.minX, fieldIconRect.maxX + 4.0, "\(railWidth) last char")
            XCTAssertLessThanOrEqual(lastChar.maxX, fieldClearRect.minX - 4.0, "\(railWidth) last char")
            XCTAssertEqual(field.searchTextBounds, text, "\(railWidth)")

            harness.window.makeFirstResponder(nil)
            pump(0.2)
            XCTAssertEqual(field.searchTextBounds, text, "\(railWidth) blurred")
            XCTAssertEqual(field.searchButtonBounds, icon, "\(railWidth) blurred")
            XCTAssertEqual(field.cancelButtonBounds, clear, "\(railWidth) blurred")
            XCTAssertFalse(field.stringValue.isEmpty, "\(railWidth) blurred")
        }
    }

    func testClickingMagnifierOnlyFocusesWithoutSubmitting() throws {
        let harness = try XCTUnwrap(makeHarness())
        let field = try focus(harness)
        let editor = try self.editor(of: field)
        editor.insertText("apple", replacementRange: NSRange(location: NSNotFound, length: 0))
        pump(0.2)
        harness.window.makeFirstResponder(nil)
        pump(0.1)

        let iconCenter = field.convert(
            NSPoint(
                x: field.searchButtonBounds.midX,
                y: field.searchButtonBounds.midY
            ),
            to: nil
        )
        let event = try XCTUnwrap(NSEvent.mouseEvent(
            with: .leftMouseDown,
            location: iconCenter,
            modifierFlags: [],
            timestamp: ProcessInfo.processInfo.systemUptime,
            windowNumber: harness.window.windowNumber,
            context: nil,
            eventNumber: 0,
            clickCount: 1,
            pressure: 1
        ))
        field.mouseDown(with: event)
        pump(0.2)

        XCTAssertTrue(
            harness.window.firstResponder === field.currentEditor()
                || harness.window.firstResponder === field,
            "clicking the magnifier must focus the field"
        )
        XCTAssertEqual(harness.model.query, "apple", "focusing must not clear or submit the query")
    }

    // MARK: - Keyboard commands

    func testEscapeClearsTheQueryThroughTheFieldEditor() throws {
        let harness = try XCTUnwrap(makeHarness())
        let field = try focus(harness)
        try editor(of: field).insertText("苹果", replacementRange: NSRange(location: NSNotFound, length: 0))
        pump(0.2)
        XCTAssertEqual(harness.model.query, "苹果")

        try editor(of: field).doCommand(by: #selector(NSResponder.cancelOperation(_:)))
        pump(0.3)

        XCTAssertEqual(
            harness.model.query,
            "",
            "Escape must clear the query before it closes the surface"
        )
    }

    // MARK: - Snippet cleaning

    func testSnippetKeepsLeadingNegativePercentage() {
        XCTAssertEqual(
            QuickSearchContent.cleanSnippet("## 收盘跌幅 -10.5% 收窄", title: "市场收盘"),
            "收盘跌幅 -10.5% 收窄"
        )
    }

    func testSnippetKeepsNegativeAtStart() {
        XCTAssertEqual(
            QuickSearchContent.cleanSnippet("-10.5% 的跌幅收窄", title: nil),
            "-10.5% 的跌幅收窄"
        )
    }

    func testSnippetKeepsNegativeAfterTitleRemoval() {
        XCTAssertEqual(
            QuickSearchContent.cleanSnippet("市场收盘：-10.5% 的跌幅收窄", title: "市场收盘"),
            "-10.5% 的跌幅收窄"
        )
        XCTAssertEqual(
            QuickSearchContent.cleanSnippet("市场收盘 -10.5% 的跌幅收窄", title: "市场收盘"),
            "-10.5% 的跌幅收窄"
        )
    }

    func testSnippetThatOnlyRepeatsTheTitleIsDropped() {
        let title = "市场收盘指数继续下跌成交额放大"
        XCTAssertNil(QuickSearchContent.cleanSnippet(title, title: title))
    }

    func testSnippetRemovesARepeatedTitlePrefix() {
        XCTAssertEqual(
            QuickSearchContent.cleanSnippet(
                "市场收盘 - 指数下跌 2.1%，成交额继续放大",
                title: "市场收盘"
            ),
            "指数下跌 2.1%，成交额继续放大"
        )
    }
}
