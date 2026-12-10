import SwiftUI
import AppKit

private enum RSSPalette {
    static func tint(for key: String) -> Color {
        let colors: [Color] = [.blue, .purple, .teal, .green, .orange, .pink, .indigo, .cyan]
        let seed = key.unicodeScalars.reduce(0) { partial, scalar in
            partial &* 31 &+ Int(scalar.value)
        }
        let index = (seed & 0x7fffffff) % colors.count
        return colors[index]
    }
}

struct RSSWaterfallView: View {
    let items: [NewsItem]
    let sourceName: String
    let state: SourceLoadState
    let displayMode: RSSSourceConfig.DisplayMode
    let textCount: Int
    let imageCount: Int
    let isExpanded: Bool
    let loadedCount: Int
    let onToggleExpand: () -> Void
    let onLoadMore: () -> Void

    private let columns = [
        GridItem(.adaptive(minimum: 170), spacing: 6)
    ]

    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    @State private var effectiveDisplayMode: RSSSourceConfig.DisplayMode?

    private var sourceTint: Color {
        RSSPalette.tint(for: sourceName)
    }

    private var resolvedMode: RSSSourceConfig.DisplayMode {
        if let effectiveDisplayMode {
            return effectiveDisplayMode
        }
        if displayMode == .image, !items.isEmpty {
            return items.contains { $0.imageURL != nil } ? .image : .text
        }
        return displayMode
    }

    private var pageSize: Int {
        resolvedMode == .image ? imageCount : textCount
    }

    private var displayItems: [NewsItem] {
        guard isExpanded else {
            return Array(items.prefix(pageSize))
        }
        return Array(items.prefix(loadedCount))
    }

    private var hasMore: Bool {
        items.count > displayItems.count
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 0) {
            sectionHeader

            if items.isEmpty {
                emptyState
            } else {
                if resolvedMode == .text {
                    textModeContent
                } else {
                    imageModeContent
                }

                if case .failed(let message) = state {
                    staleDataHint(message)
                }
            }
        }
        .padding(10)
        .newsCardSurface(rotation: -0.12)
        .onAppear {
            if effectiveDisplayMode == nil, !items.isEmpty {
                effectiveDisplayMode = resolvedMode
            }
        }
        .onChange(of: items) { _, newItems in
            if effectiveDisplayMode == nil, !newItems.isEmpty {
                effectiveDisplayMode = displayMode == .image && newItems.contains { $0.imageURL != nil } ? .image : .text
            }
        }
        .onChange(of: displayMode) { _, newMode in
            if effectiveDisplayMode == nil, !items.isEmpty {
                effectiveDisplayMode = newMode == .image && items.contains { $0.imageURL != nil } ? .image : .text
            }
        }
    }

    private var sectionHeader: some View {
        HStack(alignment: .center, spacing: 8) {
            EditorialSourceBadge(
                mark: .rss,
                fallbackTint: sourceTint,
                size: 24,
                rotation: -1
            )

            VStack(alignment: .leading, spacing: 2) {
                HStack(spacing: 6) {
                    Text(sourceName)
                        .editorialHeading(size: 13)
                        .foregroundStyle(.primary)

                    EditorialTag(text: "\(items.count) 条", fallbackTint: sourceTint)

                    EditorialTag(
                        text: resolvedMode == .image ? "rss.waterfall.imageMode".localized : "rss.waterfall.textMode".localized,
                        fallbackTint: .secondary
                    )
                }

                Text("news.clickToOpen".localized)
                    .font(.system(size: 10))
                    .foregroundStyle(.secondary)
            }

            Spacer(minLength: 8)

            if case .loading = state {
                statusPill(text: "news.loading".localized, tint: .secondary)
            } else if case .failed = state {
                statusPill(text: "news.loadFailed".localized, tint: .orange)
            }

            if items.count > pageSize {
                Button {
                    if reduceMotion {
                        onToggleExpand()
                    } else {
                        withAnimation(.spring(response: 0.28, dampingFraction: 0.86)) {
                            onToggleExpand()
                        }
                    }
                } label: {
                    Label(isExpanded ? "news.collapse".localized : L10n.string("news.expand", items.count - pageSize), systemImage: isExpanded ? "chevron.up" : "chevron.down")
                        .font(.system(size: 11, weight: .medium))
                }
                .buttonStyle(EditorialActionButtonStyle(compact: true))
                .controlSize(.small)
                .tint(sourceTint)
            }
        }
        .padding(.bottom, 6)
    }

    private var textModeContent: some View {
        LazyVStack(spacing: 0) {
            ForEach(Array(displayItems.enumerated()), id: \.element.id) { index, item in
                RSSTextRow(item: item, sourceName: sourceName)

                if index < displayItems.count - 1 {
                    Divider()
                        .padding(.leading, 12)
                        .padding(.trailing, 12)
                }
            }

            if isExpanded && hasMore {
                sentinelView
            }
        }
    }

    private var imageModeContent: some View {
        VStack(spacing: 6) {
            LazyVGrid(columns: columns, spacing: 6) {
                ForEach(displayItems) { item in
                    RSSImageCard(item: item, sourceName: sourceName)
                }
            }

            if isExpanded && hasMore {
                sentinelView
            }
        }
    }

    private var sentinelView: some View {
        Color.clear
            .frame(height: 1)
            .task(id: displayItems.count) {
                onLoadMore()
            }
    }

    private var emptyState: some View {
        HStack(spacing: 4) {
            switch state {
            case .loading:
                ProgressView()
                    .scaleEffect(0.55)
                    .frame(width: 14, height: 14)
                Text("news.loadingDots".localized)
                    .font(.system(size: 12))
                    .foregroundStyle(.tertiary)
            case .failed(let message):
                Image(systemName: "exclamationmark.triangle.fill")
                    .font(.system(size: 10))
                    .foregroundStyle(.orange)
                Text("news.loadFailed".localized)
                    .font(.system(size: 12))
                    .foregroundStyle(.secondary)
                Text(message)
                    .font(.system(size: 11))
                    .foregroundStyle(.tertiary)
                    .lineLimit(1)
            case .idle, .loaded:
                Text("news.noData".localized)
                    .font(.system(size: 12))
                    .foregroundStyle(.tertiary)
            }
            Spacer()
        }
        .padding(.vertical, 8)
    }

    private func staleDataHint(_ message: String) -> some View {
        HStack(spacing: 4) {
            Image(systemName: "exclamationmark.triangle.fill")
                .font(.system(size: 8, weight: .semibold))
            Text("news.staleCache".localized)
                .font(.system(size: 10, weight: .medium))
            Text(message)
                .font(.system(size: 10))
                .foregroundStyle(.secondary)
                .lineLimit(1)
            Spacer()
        }
        .foregroundStyle(.orange)
        .padding(.horizontal, 10)
        .padding(.vertical, 5)
        .background(.orange.opacity(0.08))
        .overlay(
            Rectangle()
                .strokeBorder(.orange.opacity(0.15), lineWidth: 1)
        )
        .editorialClipShape(cornerRadius: 10)
        .padding(.top, 8)
    }

    @ViewBuilder
    private func statusPill(text: String, tint: Color) -> some View {
        Text(text)
            .font(.system(size: 10, weight: .medium))
            .foregroundStyle(tint)
            .padding(.horizontal, 6)
            .padding(.vertical, 2)
            .background(tint.opacity(0.12))
            .editorialClipShape(cornerRadius: 20)
    }
}

struct RSSTextRow: View {
    let item: NewsItem
    let sourceName: String
    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    @Environment(AppSettings.self) private var settings
    private var researchReadingEnabled: Bool { settings.researchReadingEnabled }
    @State private var isHovering = false
    @State private var researchSignal = WorkspaceReaderResearchAssociationSignal()

    private var isRetro: Bool { settings.appTheme == .retroEditorial }
    private var hasResearchMatch: Bool {
        researchSignal.match?.isVisibleToReaders == true && researchSignal.match?.recordID != nil
    }
    private var researchURLs: [String] { [item.url, item.readerURL].compactMap { $0 } }
    private var researchTaskKey: WorkspaceReaderResearchTaskKey {
        WorkspaceReaderResearchMatcher.shared.taskKey(
            itemID: item.id,
            urls: researchURLs,
            enabled: researchReadingEnabled
        )
    }

    private var sourceTint: Color {
        tint(for: item.source)
    }

    private var cardShape: AnyShape {
        isRetro
            ? AnyShape(Rectangle())
            : AnyShape(RoundedRectangle(cornerRadius: 12, style: .continuous))
    }

    var body: some View {
        Button {
            NewsNavigationRouter.shared.open(item, surface: "menuRSSText")
        } label: {
            VStack(alignment: .leading, spacing: 4) {
                Text(item.displayTitle)
                    .font(.system(size: 12.5, weight: .medium))
                    .foregroundStyle(.primary)
                    .lineLimit(2)
                    .multilineTextAlignment(.leading)

                HStack(spacing: 4) {
                    HStack(spacing: 4) {
                        EditorialSourceBadge(mark: .rss, fallbackTint: sourceTint, size: 16)
                        Text(sourceName)
                            .font(.system(size: 10, weight: isRetro ? .black : .medium, design: isRetro ? .serif : .default))
                    }
                        .foregroundStyle(sourceTint)
                        .padding(.horizontal, 6)
                        .padding(.vertical, 2)
                        .background(sourceTint.opacity(0.12))
                        .editorialClipShape(cornerRadius: 20)

                    Spacer(minLength: 0)

                    if researchReadingEnabled, hasResearchMatch {
                        Color.clear.frame(width: 68, height: 16)
                    } else {
                        Image(systemName: "arrow.up.forward")
                            .font(.system(size: 8, weight: .semibold))
                            .foregroundStyle(.tertiary)
                            .opacity(isHovering ? 1 : 0.55)
                    }
                }
            }
            .frame(maxWidth: .infinity, alignment: .leading)
            .padding(.horizontal, 10)
            .padding(.vertical, 8)
            .background(cardBackground)
            .overlay(cardStroke)
            .contentShape(cardShape)
        }
        .buttonStyle(.plain)
        .accessibilityLabel(L10n.string("rss.waterfall.accessibility", sourceName, item.displayTitle))
        .accessibilityHint("news.openInBrowser".localized)
        .onHover { hovering in
            if reduceMotion {
                isHovering = hovering
            } else {
                withAnimation(.easeInOut(duration: 0.15)) {
                    isHovering = hovering
                }
            }
        }
        .overlay(alignment: .bottomTrailing) {
            if researchReadingEnabled, hasResearchMatch {
                ResearchAssociationBadge(item: item, match: researchSignal.match, compact: true)
                    .padding(.trailing, 10)
                    .padding(.bottom, 8)
            }
        }
        .task(id: researchTaskKey) {
            await WorkspaceReaderResearchMatcher.shared.observe(
                researchSignal,
                itemID: item.id,
                urls: researchURLs,
                enabled: researchReadingEnabled
            )
        }
        .onDisappear { WorkspaceReaderResearchMatcher.shared.removeObserver(researchSignal) }
    }

    private var cardBackground: some View {
        cardShape
            .fill(isHovering ? sourceTint.opacity(0.06) : Color.clear)
    }

    private var cardStroke: some View {
        cardShape
            .stroke(rowStrokeStyle, lineWidth: 1)
    }

    private var rowStrokeStyle: AnyShapeStyle {
        isHovering ? AnyShapeStyle(sourceTint.opacity(0.16)) : AnyShapeStyle(.separator.opacity(0.08))
    }

    private func tint(for source: NewsSource) -> Color {
        switch source {
        case .weibo:
            return .orange
        case .bilibili:
            return .pink
        case let .rss(name, _):
            return RSSPalette.tint(for: name)
        }
    }
}

struct RSSImageCard: View {
    let item: NewsItem
    let sourceName: String
    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    @Environment(AppSettings.self) private var settings
    @Environment(\.displayScale) private var displayScale
    @State private var imageLoadState: ImageLoadState = .idle
    /// URL the bitmap in `imageLoadState` belongs to. `NewsItem.id` is built
    /// from the article URL, so the same card keeps its state when a refresh
    /// swaps `imageURL`; only a bitmap whose URL still matches may be shown.
    @State private var displayedImageURL: String?
    @State private var slotWidth: CGFloat = 0
    @State private var isHovering = false

    private var isRetro: Bool { settings.appTheme == .retroEditorial }

    enum ImageLoadState {
        case idle
        case loading
        case loaded(NSImage)
        case failed
    }

    private var sourceTint: Color {
        tint(for: item.source)
    }

    /// Max decoded pixel dimension that fills the measured card slot. `nil`
    /// until the adaptive grid has settled on a width, so the first request is
    /// already the right size instead of decoding a guess and fetching again.
    private var maxPixelSize: Int? {
        guard slotWidth.isFinite, slotWidth > 1 else { return nil }
        return ImageCache.pixelSize(forPoints: slotWidth, displayScale: displayScale)
    }

    /// Size-aware identity: a resize that changes the pixel bucket re-decodes
    /// at the new size, while a per-frame width change inside the same bucket
    /// leaves the running task alone.
    private var imageRequestKey: String {
        let pixels = maxPixelSize.map { "\($0)" } ?? "pending"
        return "\(item.imageURL ?? "")|px-\(pixels)"
    }

    var body: some View {
        Button {
            NewsNavigationRouter.shared.open(item, surface: "menuRSSImage")
        } label: {
            VStack(spacing: 0) {
                ZStack(alignment: .topLeading) {
                    if case .loaded(let img) = imageLoadState, displayedImageURL == item.imageURL {
                        Image(nsImage: img)
                            .resizable()
                            .aspectRatio(16 / 9, contentMode: .fill)
                            .editorialArchiveImage()
                            .frame(height: 84)
                            .clipped()
                            .transition(reduceMotion ? .identity : .scale(scale: 0.92).combined(with: .opacity))
                    } else {
                        headerPlaceholder
                            .frame(height: 84)
                    }

                    LinearGradient(
                        colors: [Color.black.opacity(0.18), Color.black.opacity(0.03), Color.clear],
                        startPoint: .top,
                        endPoint: .bottom
                    )
                    .allowsHitTesting(false)
                    .frame(height: 84)

                    sourceBadge
                        .padding(6)
                }
                .frame(height: 84)
                .clipped()

                VStack(alignment: .leading, spacing: 4) {
                    Text(item.displayTitle)
                        .font(.system(size: 11.5, weight: .medium))
                        .foregroundStyle(.primary)
                        .lineLimit(2)

                    footerMeta
                }
                .padding(8)
                .frame(maxWidth: .infinity, alignment: .leading)
            }
            .newsCardSurface(cornerRadius: 16, rotation: 0.16, isHovering: isHovering)
            .onGeometryChange(for: CGFloat.self) { proxy in
                proxy.size.width
            } action: { newWidth in
                guard newWidth > 1, abs(newWidth - slotWidth) > 0.5 else { return }
                slotWidth = newWidth
            }
        }
        .buttonStyle(.plain)
        .accessibilityLabel(L10n.string("rss.waterfall.accessibilityDash", item.displayTitle, sourceName))
        .accessibilityHint("news.openInBrowser".localized)
        .overlay(alignment: .topTrailing) {
            ResearchAssociationBadge(item: item, compact: true)
                .padding(6)
        }
        .onHover { hovering in
            if reduceMotion {
                isHovering = hovering
            } else {
                withAnimation(.easeInOut(duration: 0.15)) {
                    isHovering = hovering
                }
            }
        }
        .task(id: imageRequestKey) {
            await loadImage()
        }
    }

    private func loadImage() async {
        guard let urlStr = item.imageURL,
              let url = URL(string: urlStr) else {
            imageLoadState = .idle
            return
        }
        guard let pixelSize = maxPixelSize else { return }

        // A width change that crosses a pixel bucket asks for a sharper decode.
        // Keep the current bitmap on screen until it arrives so a live resize
        // never flashes the placeholder. Only a bitmap decoded for this same
        // URL may be kept; a swapped image URL starts from the placeholder so
        // a stale thumbnail is never shown.
        let keepsCurrentImage: Bool
        if case .loaded = imageLoadState, displayedImageURL == urlStr {
            keepsCurrentImage = true
        } else {
            keepsCurrentImage = false
            imageLoadState = .loading
        }
        let loaded = await ImageCache.shared.image(for: url, maxPixelSize: pixelSize)
        guard !Task.isCancelled else { return }

        if let loaded {
            displayedImageURL = urlStr
            if reduceMotion {
                imageLoadState = .loaded(loaded)
            } else {
                withAnimation(.easeInOut(duration: 0.18)) {
                    imageLoadState = .loaded(loaded)
                }
            }
        } else if keepsCurrentImage {
            // The new bucket failed but the bitmap on screen was decoded for
            // this URL, so keep it rather than reverting to the error state.
        } else {
            imageLoadState = .failed
        }
    }

    private var headerPlaceholder: some View {
        ZStack {
            RoundedRectangle(cornerRadius: 0, style: .continuous)
                .fill(sourceTint.opacity(0.12))

            if case .loading = imageLoadState {
                ProgressView()
                    .controlSize(.small)
            } else {
                VStack(spacing: 4) {
                    Image(systemName: "photo")
                        .font(.system(size: 18, weight: .semibold))
                        .foregroundStyle(sourceTint)
                    Text("rss.waterfall.imagePlaceholder".localized)
                        .font(.system(size: 11, weight: .medium))
                        .foregroundStyle(.secondary)
                }
            }
        }
    }

    private var sourceBadge: some View {
        HStack(spacing: 4) {
            EditorialSourceBadge(mark: .rss, fallbackTint: sourceTint, size: 16)
            Text(item.source.displayName)
                .font(.system(size: 10, weight: isRetro ? .black : .medium, design: isRetro ? .serif : .default))
                .lineLimit(1)
        }
        .foregroundStyle(sourceTint)
        .padding(.horizontal, 6)
        .padding(.vertical, 2)
        .background(sourceTint.opacity(0.12))
        .editorialClipShape(cornerRadius: 20)
        .accessibilityHidden(true)
    }

    private var footerMeta: some View {
        HStack(alignment: .center, spacing: 4) {
            Text("rss.readOriginal".localized)
                .font(.system(size: 10, weight: .medium))
                .foregroundStyle(.secondary)

            Spacer(minLength: 0)

            Image(systemName: "arrow.up.forward")
                .font(.system(size: 8, weight: .semibold))
                .foregroundStyle(.tertiary)
                .opacity(isHovering ? 1 : 0.55)
        }
    }

    private func tint(for source: NewsSource) -> Color {
        switch source {
        case .weibo:
            return .orange
        case .bilibili:
            return .pink
        case let .rss(name, _):
            return RSSPalette.tint(for: name)
        }
    }
}
