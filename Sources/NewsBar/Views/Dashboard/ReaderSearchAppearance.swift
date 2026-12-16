import SwiftUI

/// Geometry shared by the search rail shell and its self-drawn controls.
///
/// All values are in points with the rail's leading edge at x = 0. The shell
/// gives the native search field the net width minus the trailing submit
/// reserve once; children never subtract it again.
enum ReaderSearchMetrics {
    // Top control region: 8 + 32 + 8 + 36 + 12 = 96.
    static let headerHeight: CGFloat = 96
    static let topInset: CGFloat = 8
    static let segmentRowHeight: CGFloat = 32
    static let rowSpacing: CGFloat = 8
    static let searchFieldHeight: CGFloat = 36
    static let bottomInset: CGFloat = 12

    static let horizontalInset: CGFloat = 16
    static let searchFieldCornerRadius: CGFloat = 18
    static let submitVisualDiameter: CGFloat = 24
    static let submitHitSize: CGFloat = 30
    static let submitVisualInset: CGFloat = 3
    static let submitTrailingInset: CGFloat = 3
    static let searchFieldControlGap: CGFloat = 4
    static let topControlHitSize: CGFloat = 28

    static let statusRowMinHeight: CGFloat = 38
    static let actionMinHitHeight: CGFloat = 28

    static let cardCornerRadius: CGFloat = 14
    static let cardTopMargin: CGFloat = 8
    static let cardBottomMargin: CGFloat = 6
    static let cardHorizontalPadding: CGFloat = 12
    static let cardTopPadding: CGFloat = 8
    static let cardBottomPadding: CGFloat = 10
    static let cardHeaderBodySpacing: CGFloat = 2
    static let cardHeaderMinHeight: CGFloat = 28

    static let quoteIndent: CGFloat = 10
    static let quoteRuleWidth: CGFloat = 1
    static let quoteFontSize: CGFloat = 12
    static let answerFontSize: CGFloat = 15
    static let labelFontSize: CGFloat = 12

    static let fieldTop: CGFloat = topInset + segmentRowHeight + rowSpacing

    static func searchFieldRect(railWidth: CGFloat) -> CGRect {
        CGRect(
            x: horizontalInset,
            y: fieldTop,
            width: max(0, railWidth - horizontalInset * 2),
            height: searchFieldHeight
        )
    }

    /// The 30×30 hit rectangle for the submit/stop circle. For 340pt rails it
    /// starts at x = 291; for 360pt rails at x = 311. The visual 24pt circle is
    /// inset 3pt inside it.
    static func submitRect(railWidth: CGFloat) -> CGRect {
        CGRect(
            x: railWidth - horizontalInset - submitTrailingInset - submitHitSize,
            y: fieldTop + (searchFieldHeight - submitHitSize) / 2,
            width: submitHitSize,
            height: submitHitSize
        )
    }

    /// The visible 24pt circle inside `submitRect(railWidth:)`.
    static func submitVisualRect(railWidth: CGFloat) -> CGRect {
        submitRect(railWidth: railWidth).insetBy(
            dx: submitVisualInset,
            dy: submitVisualInset
        )
    }

    /// Width handed to the native search field: net rail width minus the
    /// submit hit width, its trailing inset, and the HStack gap. The native
    /// field keeps its own leading icon, clear button, and field editor.
    static func searchFieldInputWidth(railWidth: CGFloat) -> CGFloat {
        max(
            0,
            (railWidth - horizontalInset * 2)
                - submitHitSize
                - submitTrailingInset
                - searchFieldControlGap
        )
    }
}

/// Which single material or solid surface the top search region should draw.
///
/// Paper wins over every system capability, and either accessibility switch
/// wins over Liquid Glass. The resolver is pure so the shell and tests agree.
enum ReaderSearchSurface: Equatable, Sendable {
    case paper
    case opaque
    case glass
    case material

    static func resolve(
        retro: Bool,
        reduceTransparency: Bool,
        increasedContrast: Bool,
        glassAvailable: Bool
    ) -> Self {
        if retro { return .paper }
        if reduceTransparency || increasedContrast { return .opaque }
        return glassAvailable ? .glass : .material
    }

    /// Runtime availability only. A mixed new-compiler/old-SDK build must pass
    /// `false` here or use the matching SDK; `#if compiler` alone cannot prove
    /// the SDK exposes `glassEffect`.
    static var systemGlassAvailable: Bool {
        #if compiler(>=6.2)
        if #available(macOS 26.0, *) {
            return true
        }
        #endif
        return false
    }
}

/// The one background layer for the search rail's top navigation + input
/// region. It draws either paper, one solid fallback, one material, or one
/// native regular glass shape; never a material underneath glass, and never
/// an extra stroke on the glass branch.
struct ReaderSearchTopBackground<S: Shape>: View {
    let surface: ReaderSearchSurface
    let shape: S
    let increasedContrast: Bool

    @Environment(\.colorScheme) private var colorScheme

    init(surface: ReaderSearchSurface, shape: S, increasedContrast: Bool = false) {
        self.surface = surface
        self.shape = shape
        self.increasedContrast = increasedContrast
    }

    init(
        shape: S,
        retro: Bool,
        reduceTransparency: Bool,
        increasedContrast: Bool,
        glassAvailable: Bool = ReaderSearchSurface.systemGlassAvailable
    ) {
        self.surface = ReaderSearchSurface.resolve(
            retro: retro,
            reduceTransparency: reduceTransparency,
            increasedContrast: increasedContrast,
            glassAvailable: glassAvailable
        )
        self.shape = shape
        self.increasedContrast = increasedContrast
    }

    var body: some View {
        Group {
            switch surface {
            case .paper:
                shape.fill(RetroEditorialTokens.paper)
            case .opaque:
                shape.fill(opaqueFill)
                    .overlay(shape.stroke(opaqueBorder, lineWidth: 1))
            case .material:
                shape.fill(.regularMaterial)
            case .glass:
                glassContent
            }
        }
        .allowsHitTesting(false)
        .accessibilityHidden(true)
    }

    @ViewBuilder
    private var glassContent: some View {
        #if compiler(>=6.2)
        if #available(macOS 26.0, *) {
            Color.clear.glassEffect(.regular, in: shape)
        } else {
            shape.fill(.regularMaterial)
        }
        #else
        shape.fill(.regularMaterial)
        #endif
    }

    private var opaqueFill: Color {
        Color(nsColor: .windowBackgroundColor)
    }

    private var opaqueBorder: Color {
        increasedContrast
            ? Color(nsColor: .labelColor).opacity(0.55)
            : Color(nsColor: .separatorColor).opacity(0.55)
    }
}

/// Theme-aware colors for the solid AI summary card. The card is not glass and
/// has no outer shadow; hierarchy comes from its low-chroma solid fill, accent
/// label, and typography.
enum ReaderSearchCardPalette {
    static func fill(isRetro: Bool, colorScheme: ColorScheme) -> Color {
        if isRetro { return RetroEditorialTokens.raisedPaper }
        switch colorScheme {
        case .dark:
            return Color(red: 42.0 / 255.0, green: 52.0 / 255.0, blue: 69.0 / 255.0)
        default:
            return Color(red: 234.0 / 255.0, green: 241.0 / 255.0, blue: 251.0 / 255.0)
        }
    }

    static func ink(isRetro: Bool) -> Color {
        isRetro ? RetroEditorialTokens.ink : Color(nsColor: .labelColor)
    }

    static func accent(
        isRetro: Bool,
        colorScheme: ColorScheme,
        increasedContrast: Bool
    ) -> Color {
        if isRetro { return RetroEditorialTokens.brick }
        if increasedContrast { return Color(nsColor: .labelColor) }
        switch colorScheme {
        case .dark:
            return Color(red: 131.0 / 255.0, green: 186.0 / 255.0, blue: 255.0 / 255.0)
        default:
            return Color(red: 6.0 / 255.0, green: 89.0 / 255.0, blue: 191.0 / 255.0)
        }
    }

    static func muted(isRetro: Bool) -> Color {
        isRetro
            ? RetroEditorialTokens.fadedInk
            : Color(nsColor: .secondaryLabelColor)
    }

    static func rule(isRetro: Bool, colorScheme: ColorScheme) -> Color {
        if isRetro { return RetroEditorialTokens.rule.opacity(0.28) }
        return Color(nsColor: .separatorColor).opacity(colorScheme == .dark ? 0.55 : 0.45)
    }
}
