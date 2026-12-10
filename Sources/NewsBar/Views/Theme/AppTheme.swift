import SwiftUI

/// The theme a chrome component should draw. Keeping this separate from
/// `AppSettings` lets standalone panels and previews render without injecting
/// the whole settings object; the default is the modern theme.
private struct NewsBarThemeKey: EnvironmentKey {
    static let defaultValue: AppTheme = .modern
}

extension EnvironmentValues {
    var newsBarTheme: AppTheme {
        get { self[NewsBarThemeKey.self] }
        set { self[NewsBarThemeKey.self] = newValue }
    }
}

enum RetroEditorialTokens {
    static let paper = Color(red: 0.94, green: 0.87, blue: 0.76)
    static let raisedPaper = Color(red: 0.98, green: 0.92, blue: 0.83)
    static let brick = Color(red: 0.62, green: 0.15, blue: 0.10)
    static let ink = Color(red: 0.08, green: 0.07, blue: 0.06)
    static let fadedInk = Color(red: 0.30, green: 0.25, blue: 0.20)
    static let rule = Color(red: 0.12, green: 0.10, blue: 0.08)
    static let mutedBrick = Color(red: 0.48, green: 0.13, blue: 0.09)
}

enum EditorialButtonTone {
    case primary
    case prominent
    case secondary
    case destructive
    /// The chosen item in a segmented row. Filled in both themes so the
    /// selection stays visible on paper and on material.
    case selected
}

/// A concrete shape for cards, pills and buttons so SwiftUI does not have to
/// erase to `AnyShape` on every body evaluation.
struct EditorialSurfaceShape: Shape, InsettableShape {
    var cornerRadius: CGFloat
    var isRetro: Bool
    var insetAmount: CGFloat = 0

    func path(in rect: CGRect) -> Path {
        let rect = rect.insetBy(dx: insetAmount, dy: insetAmount)
        if isRetro {
            return Rectangle().path(in: rect)
        }
        return RoundedRectangle(cornerRadius: cornerRadius, style: .continuous).path(in: rect)
    }

    func inset(by amount: CGFloat) -> EditorialSurfaceShape {
        var copy = self
        copy.insetAmount += amount
        return copy
    }
}

enum EditorialSurfaceTokens {
    /// Solid card fill. The window itself provides the opaque content surface;
    /// cards only paint one layer and rely on the hairline border for
    /// separation. Reduce Transparency uses a fully opaque control background
    /// so a card never disappears into the window.
    static func cardFill(colorScheme: ColorScheme, reduceTransparency: Bool) -> Color {
        if reduceTransparency {
            return Color(nsColor: .controlBackgroundColor)
        }
        return Color(nsColor: .controlBackgroundColor)
            .opacity(colorScheme == .dark ? 0.82 : 0.78)
    }
}

enum EditorialSourceMark {
    case weibo
    case bilibili
    case rss

    var monogram: String {
        switch self {
        case .weibo: return "热"
        case .bilibili: return "B"
        case .rss: return "R"
        }
    }

    var imprint: String {
        switch self {
        case .weibo: return "WEIBO"
        case .bilibili: return "BILI"
        case .rss: return "WIRE"
        }
    }

    var modernSymbol: String {
        switch self {
        case .weibo: return "flame.fill"
        case .bilibili: return "play.rectangle.fill"
        case .rss: return "antenna.radiowaves.left.and.right"
        }
    }
}

struct EditorialSourceBadge: View {
    @Environment(AppSettings.self) private var settings

    let mark: EditorialSourceMark
    var fallbackTint: Color
    var size: CGFloat = 30
    var rotation: Double = 0

    private var retro: Bool { settings.appTheme == .retroEditorial }

    var body: some View {
        Group {
            if retro {
                ZStack {
                    Rectangle()
                        .fill(RetroEditorialTokens.ink.opacity(0.72))
                        .offset(x: 2, y: 2)

                    Rectangle()
                        .fill(RetroEditorialTokens.raisedPaper)
                        .overlay {
                            Rectangle()
                                .strokeBorder(RetroEditorialTokens.ink, lineWidth: 1.4)
                        }

                    VStack(spacing: 0) {
                        Text(mark.monogram)
                            .font(.system(size: size * 0.45, weight: .black, design: .serif))
                            .minimumScaleFactor(0.65)
                            .lineLimit(1)

                        Rectangle()
                            .fill(RetroEditorialTokens.brick)
                            .frame(height: max(2, size * 0.08))

                        Text(mark.imprint)
                            .font(.system(size: max(5, size * 0.18), weight: .black, design: .monospaced))
                            .tracking(size >= 28 ? 0.35 : 0)
                            .minimumScaleFactor(0.62)
                            .lineLimit(1)
                            .foregroundStyle(RetroEditorialTokens.brick)
                    }
                    .padding(.horizontal, 3)
                    .padding(.vertical, 2)
                }
                .rotationEffect(.degrees(rotation))
            } else {
                EditorialSymbolBadge(
                    symbol: mark.modernSymbol,
                    fallbackTint: fallbackTint,
                    size: size
                )
            }
        }
        .frame(width: size, height: size)
        .accessibilityHidden(true)
    }
}

struct EditorialSymbolBadge: View {
    @Environment(AppSettings.self) private var settings

    let symbol: String
    var fallbackTint: Color = .accentColor
    var size: CGFloat = 28
    var rotation: Double = -1.5

    private var retro: Bool { settings.appTheme == .retroEditorial }

    var body: some View {
        ZStack {
            if retro {
                Rectangle()
                    .fill(RetroEditorialTokens.brick)
                    .overlay {
                        Rectangle()
                            .strokeBorder(RetroEditorialTokens.ink, lineWidth: 1.4)
                    }
                    .shadow(color: RetroEditorialTokens.ink.opacity(0.7), radius: 0, x: 2, y: 2)
            } else {
                RoundedRectangle(cornerRadius: min(11, size * 0.36), style: .continuous)
                    .fill(fallbackTint.opacity(0.16))
            }

            Image(systemName: symbol)
                .font(.system(size: size * 0.43, weight: .black))
                .foregroundStyle(retro ? RetroEditorialTokens.raisedPaper : fallbackTint)
        }
        .frame(width: size, height: size)
        .rotationEffect(.degrees(retro ? rotation : 0))
        .accessibilityHidden(true)
    }
}

struct EditorialTag: View {
    @Environment(AppSettings.self) private var settings

    let text: String
    var fallbackTint: Color = .secondary
    var filled = false

    private var retro: Bool { settings.appTheme == .retroEditorial }

    var body: some View {
        Text(text.uppercased())
            .font(.system(size: 9, weight: .black, design: retro ? .serif : .default))
            .tracking(retro ? 0.8 : 0)
            .foregroundStyle(retro && filled ? RetroEditorialTokens.raisedPaper : (retro ? RetroEditorialTokens.brick : fallbackTint))
            .padding(.horizontal, retro ? 7 : 6)
            .padding(.vertical, retro ? 3 : 2)
            .background {
                if retro {
                    Rectangle().fill(filled ? RetroEditorialTokens.brick : RetroEditorialTokens.raisedPaper)
                } else {
                    Capsule().fill(fallbackTint.opacity(0.12))
                }
            }
            .overlay {
                if retro {
                    Rectangle().strokeBorder(RetroEditorialTokens.ink, lineWidth: 1)
                }
            }
    }
}

struct EditorialSectionHeading: View {
    @Environment(AppSettings.self) private var settings

    let index: String
    let title: String
    let subtitle: String

    private var retro: Bool { settings.appTheme == .retroEditorial }

    var body: some View {
        HStack(alignment: .firstTextBaseline, spacing: 10) {
            Text(index)
                .font(.system(size: 12, weight: .black, design: retro ? .monospaced : .default))
                .foregroundStyle(.white)
                .frame(width: 28, height: 24)
                .background(retro ? RetroEditorialTokens.brick : Color.accentColor)
                .overlay {
                    if retro {
                        Rectangle().strokeBorder(RetroEditorialTokens.ink, lineWidth: 1.2)
                    }
                }
                .editorialClipShape(cornerRadius: 6)

            VStack(alignment: .leading, spacing: 1) {
                Text(title.uppercased())
                    .font(.system(size: 17, weight: retro ? .black : .semibold, design: retro ? .serif : .default))
                    .tracking(retro ? 0.5 : 0)
                Text(subtitle)
                    .font(.system(size: 10, weight: .medium, design: retro ? .serif : .default))
                    .foregroundStyle(retro ? RetroEditorialTokens.fadedInk : .secondary)
                    .lineLimit(1)
                    .truncationMode(.tail)
            }

            Spacer(minLength: 8)

            Rectangle()
                .fill(retro ? RetroEditorialTokens.ink : Color(nsColor: .separatorColor))
                .frame(minWidth: 24, maxWidth: 96, minHeight: 2, maxHeight: 2)
        }
        .accessibilityElement(children: .combine)
    }
}

struct EditorialActionButtonStyle: ButtonStyle {
    @Environment(AppSettings.self) private var settings
    @Environment(\.isEnabled) private var isEnabled

    var tone: EditorialButtonTone = .secondary
    var compact = false

    private var retro: Bool { settings.appTheme == .retroEditorial }

    func makeBody(configuration: Configuration) -> some View {
        configuration.label
            .font(.system(size: compact ? 10 : 11, weight: retro ? .black : .medium, design: retro ? .serif : .default))
            .tracking(retro ? 0.35 : 0)
            .foregroundStyle(foregroundColor)
            .padding(.horizontal, compact ? 8 : 11)
            .padding(.vertical, compact ? 4 : 6)
            .background { buttonBackground }
            .overlay { buttonBorder }
            .clipShape(buttonShape)
            .background {
                if retro && isEnabled {
                    Rectangle()
                        .fill(RetroEditorialTokens.ink.opacity(0.7))
                        .offset(x: 2, y: 2)
                }
            }
            .offset(x: configuration.isPressed && retro ? 1 : 0, y: configuration.isPressed && retro ? 1 : 0)
            .opacity(isEnabled ? (configuration.isPressed ? 0.78 : 1) : 0.45)
            .animation(.easeOut(duration: 0.1), value: configuration.isPressed)
    }

    private var foregroundColor: Color {
        guard retro else { return tone == .selected || tone == .prominent ? .white : .primary }
        switch tone {
        case .primary, .prominent, .selected, .destructive: return RetroEditorialTokens.raisedPaper
        case .secondary: return RetroEditorialTokens.ink
        }
    }

    @ViewBuilder
    private var buttonBackground: some View {
        if retro {
            Rectangle().fill(retroFill)
        } else if tone == .selected || tone == .prominent {
            RoundedRectangle(cornerRadius: 7, style: .continuous)
                .fill(Color.accentColor)
        } else {
            RoundedRectangle(cornerRadius: 7, style: .continuous)
                .fill(.quaternary.opacity(0.65))
        }
    }

    @ViewBuilder
    private var buttonBorder: some View {
        if retro {
            Rectangle().strokeBorder(RetroEditorialTokens.ink, lineWidth: 1.2)
        } else if tone == .selected || tone == .prominent {
            RoundedRectangle(cornerRadius: 7, style: .continuous)
                .strokeBorder(Color.accentColor, lineWidth: 1)
        } else {
            RoundedRectangle(cornerRadius: 7, style: .continuous)
                .strokeBorder(Color(nsColor: .separatorColor).opacity(0.35), lineWidth: 1)
        }
    }

    private var buttonShape: EditorialSurfaceShape {
        EditorialSurfaceShape(cornerRadius: 7, isRetro: retro)
    }

    private var retroFill: Color {
        switch tone {
        case .primary, .prominent, .selected: return RetroEditorialTokens.brick
        case .secondary: return RetroEditorialTokens.raisedPaper
        case .destructive: return RetroEditorialTokens.ink
        }
    }
}

/// The retro theme paints its own paper. The modern theme deliberately paints
/// nothing: the window, sheet, popover and toolbar already provide the correct
/// system background and Liquid Glass material. Painting another material here
/// would cover them and, inside an opaque window, collapse into a flat grey
/// sheet because there is no desktop behind it to sample.
struct AppThemeBackground: View {
    @Environment(AppSettings.self) private var settings

    var body: some View {
        Group {
            if settings.appTheme == .retroEditorial {
                ZStack {
                    LinearGradient(
                        colors: [
                            RetroEditorialTokens.raisedPaper,
                            RetroEditorialTokens.paper,
                            RetroEditorialTokens.raisedPaper.opacity(0.92)
                        ],
                        startPoint: .topLeading,
                        endPoint: .bottomTrailing
                    )
                    RetroPaperGrain()
                }
            } else {
                Color.clear
            }
        }
        .ignoresSafeArea()
        .accessibilityHidden(true)
    }
}

private struct RetroPaperGrain: View {
    var body: some View {
        Canvas { context, size in
            if let image = Self.grainImage(for: size) {
                context.draw(Image(decorative: image, scale: 1), in: CGRect(origin: .zero, size: size))
            }
        }
        .blendMode(.multiply)
        .allowsHitTesting(false)
    }

    /// Rasterise the fixed-seed grain once per size; the 600+ dot loop only
    /// runs when the canvas size changes instead of on every re-render.
    private static func grainImage(for size: CGSize) -> CGImage? {
        let key = "\(Int(size.width))x\(Int(size.height))"
        if let cached = Self.cache[key] { return cached }

        guard size.width > 0, size.height > 0 else { return nil }
        let scale: CGFloat = 1
        let pixelWidth = Int(size.width * scale)
        let pixelHeight = Int(size.height * scale)
        guard pixelWidth > 0, pixelHeight > 0,
              let ctx = CGContext(
                  data: nil,
                  width: pixelWidth,
                  height: pixelHeight,
                  bitsPerComponent: 8,
                  bytesPerRow: 0,
                  space: CGColorSpaceCreateDeviceRGB(),
                  bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue
              ) else { return nil }

        ctx.setFillColor(RetroEditorialTokens.ink.opacity(0.075).cgColor ?? CGColor(gray: 0, alpha: 1))
        var seed: UInt64 = 0x1966_0421
        // Dot placement and count derive from the integer raster size, the same
        // value the cache is keyed on, so a regenerated entry is byte-identical
        // to the evicted one rather than drifting with the fractional width of
        // the moment.
        let dotCount = max(220, Int((CGFloat(pixelWidth) * CGFloat(pixelHeight)) / 1_600))
        for _ in 0..<dotCount {
            seed = seed &* 6_364_136_223_846_793_005 &+ 1
            let x = CGFloat(seed % 10_000) / 10_000 * CGFloat(pixelWidth)
            seed = seed &* 6_364_136_223_846_793_005 &+ 1
            let y = CGFloat(seed % 10_000) / 10_000 * CGFloat(pixelHeight)
            seed = seed &* 6_364_136_223_846_793_005 &+ 1
            let diameter = CGFloat(1 + seed % 3) * 0.42
            ctx.fillEllipse(in: CGRect(x: x * scale, y: y * scale, width: diameter * scale, height: diameter * scale))
        }

        guard let image = ctx.makeImage() else { return nil }
        Self.store(image, for: key)
        return image
    }

    /// A live resize asks for one rasterisation per intermediate size, so an
    /// unbounded dictionary pinned a full-window bitmap for every width the
    /// window ever had. The pattern depends only on the integer raster size
    /// (fixed seed, no time or randomness), so an evicted size regenerates the
    /// same grain the next time the window returns to it. Both bounds are
    /// insertion-order limits, and the newest entry always survives.
    private static func store(_ image: CGImage, for key: String) {
        if Self.cache[key] == nil {
            Self.order.append(key)
        }
        Self.cache[key] = image
        Self.bytes[key] = image.bytesPerRow * image.height
        var total = Self.bytes.values.reduce(0, +)
        while Self.order.count > 1,
              (Self.order.count > Self.countLimit || total > Self.byteLimit) {
            let evicted = Self.order.removeFirst()
            total -= Self.bytes.removeValue(forKey: evicted) ?? 0
            Self.cache.removeValue(forKey: evicted)
        }
    }

    private static let countLimit = 4
    private static let byteLimit = 64 * 1024 * 1024
    private static var cache: [String: CGImage] = [:]
    private static var order: [String] = []
    private static var bytes: [String: Int] = [:]
}

private struct AppThemeSurfaceModifier: ViewModifier {
    @Environment(AppSettings.self) private var settings

    func body(content: Content) -> some View {
        content
            .fontDesign(settings.appTheme == .retroEditorial ? .serif : nil)
            .tint(settings.appTheme == .retroEditorial ? RetroEditorialTokens.brick : .accentColor)
            .foregroundStyle(settings.appTheme == .retroEditorial ? RetroEditorialTokens.ink : .primary)
            .environment(\.newsBarTheme, settings.appTheme)
            // The modern theme leaves the background to the host window, sheet
            // or popover. Only the retro paper is painted by the app.
            .background {
                if settings.appTheme == .retroEditorial {
                    AppThemeBackground()
                }
            }
    }
}

private struct NewsCardSurfaceModifier: ViewModifier {
    @Environment(AppSettings.self) private var settings
    @Environment(\.colorScheme) private var colorScheme
    @Environment(\.accessibilityReduceTransparency) private var reduceTransparency
    @Environment(\.colorSchemeContrast) private var colorSchemeContrast
    let cornerRadius: CGFloat
    let rotation: Double
    let isHovering: Bool

    private var retro: Bool { settings.appTheme == .retroEditorial }
    private var radius: CGFloat { retro ? 0 : cornerRadius }
    private var shadowOffset: CGFloat { isHovering ? 5 : 3 }

    private var shape: EditorialSurfaceShape {
        EditorialSurfaceShape(cornerRadius: radius, isRetro: retro)
    }

    private var fill: Color {
        if retro { return RetroEditorialTokens.raisedPaper }
        return EditorialSurfaceTokens.cardFill(colorScheme: colorScheme, reduceTransparency: reduceTransparency)
    }

    private var borderColor: Color {
        if retro { return RetroEditorialTokens.rule }
        return Color(nsColor: .separatorColor)
            .opacity(colorSchemeContrast == .increased ? 1.0 : 0.34)
    }

    private var borderWidth: CGFloat {
        if retro { return 1.7 }
        return colorSchemeContrast == .increased ? 1.5 : 1
    }

    func body(content: Content) -> some View {
        content
            .background { shape.fill(fill) }
            .overlay {
                if !retro {
                    shape
                        .fill(Color.primary.opacity(isHovering ? 0.035 : 0))
                        .allowsHitTesting(false)
                }
            }
            .overlay {
                shape.strokeBorder(borderColor, lineWidth: borderWidth)
                    .allowsHitTesting(false)
            }
            .overlay(alignment: .top) {
                if retro {
                    Rectangle()
                        .fill(RetroEditorialTokens.brick)
                        .frame(height: 4)
                        .allowsHitTesting(false)
                }
            }
            .clipShape(shape)
            .background {
                if retro {
                    Rectangle()
                        .fill(RetroEditorialTokens.ink.opacity(isHovering ? 0.82 : 0.68))
                        .offset(x: shadowOffset, y: shadowOffset)
                }
            }
            .rotationEffect(.degrees(retro ? rotation : 0))
    }
}

/// Chrome for a floating panel that sits above the reading surface. The modern
/// theme uses one standard material layer; the retro theme uses opaque paper,
/// a hard ink border and an offset shadow, matching the rest of the paper skin.
private struct AppFloatingPanelSurfaceModifier<S: InsettableShape>: ViewModifier {
    @Environment(\.newsBarTheme) private var theme
    let shape: S
    let shadowRadius: CGFloat
    let shadowX: CGFloat
    let shadowY: CGFloat

    @ViewBuilder
    func body(content: Content) -> some View {
        if theme == .retroEditorial {
            content
                .background(Rectangle().fill(RetroEditorialTokens.raisedPaper))
                .overlay(Rectangle().strokeBorder(RetroEditorialTokens.ink, lineWidth: 1.2))
                .background(
                    Rectangle()
                        .fill(RetroEditorialTokens.ink.opacity(0.7))
                        .offset(x: 3, y: 3)
                )
        } else {
            content
                .background(shape.fill(.regularMaterial))
                .overlay(shape.strokeBorder(.quaternary, lineWidth: 1))
                .shadow(
                    color: .black.opacity(0.16),
                    radius: shadowRadius,
                    x: shadowX,
                    y: shadowY
                )
        }
    }
}

private struct EditorialImageModifier: ViewModifier {
    @Environment(AppSettings.self) private var settings

    func body(content: Content) -> some View {
        content
            .saturation(settings.appTheme == .retroEditorial ? 0 : 1)
            .contrast(settings.appTheme == .retroEditorial ? 1.16 : 1)
            .brightness(settings.appTheme == .retroEditorial ? -0.035 : 0)
    }
}

private struct EditorialHeadingModifier: ViewModifier {
    @Environment(AppSettings.self) private var settings
    let size: CGFloat

    func body(content: Content) -> some View {
        content.font(
            settings.appTheme == .retroEditorial
                ? .system(size: size, weight: .black, design: .serif)
                : .system(size: size, weight: .semibold)
        )
    }
}

private struct EditorialMastheadModifier: ViewModifier {
    @Environment(AppSettings.self) private var settings

    func body(content: Content) -> some View {
        content
            .background(settings.appTheme == .retroEditorial ? RetroEditorialTokens.raisedPaper : .clear)
            .overlay(alignment: .bottom) {
                Rectangle()
                    .fill(settings.appTheme == .retroEditorial ? RetroEditorialTokens.brick : Color(nsColor: .separatorColor))
                    .frame(height: settings.appTheme == .retroEditorial ? 3 : 1)
            }
    }
}

private struct EditorialClipShapeModifier: ViewModifier {
    @Environment(AppSettings.self) private var settings
    let cornerRadius: CGFloat

    func body(content: Content) -> some View {
        content.clipShape(
            EditorialSurfaceShape(
                cornerRadius: cornerRadius,
                isRetro: settings.appTheme == .retroEditorial
            )
        )
    }
}

private struct ReaderSurfaceModifier: ViewModifier {
    @Environment(AppSettings.self) private var settings
    let cornerRadius: CGFloat

    private var radius: CGFloat {
        settings.appTheme == .retroEditorial ? 0 : cornerRadius
    }

    func body(content: Content) -> some View {
        content
            .background(Color(nsColor: .windowBackgroundColor))
            .clipShape(EditorialSurfaceShape(cornerRadius: radius, isRetro: radius == 0))
            .overlay {
                EditorialSurfaceShape(cornerRadius: radius, isRetro: radius == 0)
                    .strokeBorder(Color(nsColor: .separatorColor).opacity(0.45), lineWidth: 1)
                    .allowsHitTesting(false)
            }
    }
}

extension View {
    func appThemeSurface() -> some View {
        modifier(AppThemeSurfaceModifier())
    }

    /// Shared chrome for a floating panel above the reading surface.
    func floatingPanelSurface<S: InsettableShape>(
        _ shape: S,
        shadowRadius: CGFloat = 14,
        shadowX: CGFloat = 0,
        shadowY: CGFloat = 4
    ) -> some View {
        modifier(
            AppFloatingPanelSurfaceModifier(
                shape: shape,
                shadowRadius: shadowRadius,
                shadowX: shadowX,
                shadowY: shadowY
            )
        )
    }

    func newsCardSurface(
        cornerRadius: CGFloat = 18,
        rotation: Double = 0,
        isHovering: Bool = false
    ) -> some View {
        modifier(
            NewsCardSurfaceModifier(
                cornerRadius: cornerRadius,
                rotation: rotation,
                isHovering: isHovering
            )
        )
    }

    func editorialArchiveImage() -> some View {
        modifier(EditorialImageModifier())
    }

    func editorialHeading(size: CGFloat) -> some View {
        modifier(EditorialHeadingModifier(size: size))
    }

    func editorialMasthead() -> some View {
        modifier(EditorialMastheadModifier())
    }

    func editorialClipShape(cornerRadius: CGFloat) -> some View {
        modifier(EditorialClipShapeModifier(cornerRadius: cornerRadius))
    }

    /// Opaque chrome for the reader. An opaque WKWebView does not benefit from
    /// a material behind it, so avoid the extra compositing pass.
    func readerSurface(cornerRadius: CGFloat = 12) -> some View {
        modifier(ReaderSurfaceModifier(cornerRadius: cornerRadius))
    }
}
