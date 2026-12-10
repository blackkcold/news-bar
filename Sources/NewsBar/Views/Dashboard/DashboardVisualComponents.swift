import AppKit
import SwiftUI

// MARK: - Dashboard Hot Trend Card

struct DashboardHotTrendCard: View {
    let source: NewsSource
    let items: [NewsItem]
    var collapsedLimit: Int = 5

    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    @State private var isExpanded = false

    private var presentation: DashboardTrendPresentation {
        DashboardTrendPresentation(for: source)
    }

    private var visibleItems: [NewsItem] {
        guard !isExpanded else { return items }
        return Array(items.prefix(collapsedLimit))
    }

    private var hiddenCount: Int {
        max(0, items.count - visibleItems.count)
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 0) {
            header

            if items.isEmpty {
                emptyState
            } else {
                LazyVStack(spacing: 0) {
                    ForEach(Array(visibleItems.enumerated()), id: \.element.id) { index, item in
                        DashboardTrendRow(
                            item: item,
                            sourceLabel: presentation.title,
                            sourceMark: presentation.mark,
                            accent: presentation.accent,
                            rankFallback: index + 1,
                            reduceMotion: reduceMotion
                        )

                        if index < visibleItems.count - 1 {
                            Divider().padding(.horizontal, 14)
                        }
                    }
                }

                if hiddenCount > 0 {
                    footerButton
                }
            }
        }
        .padding(14)
        .newsCardSurface(rotation: presentation.title == "微博热搜" ? -0.16 : 0.16)
    }

    private var header: some View {
        HStack(alignment: .center, spacing: 10) {
            EditorialSourceBadge(
                mark: presentation.mark,
                fallbackTint: presentation.accent,
                size: 30,
                rotation: presentation.title == "微博热搜" ? -2 : 2
            )

            VStack(alignment: .leading, spacing: 2) {
                HStack(spacing: 6) {
                    Text(presentation.title)
                        .editorialHeading(size: 14)
                        .foregroundStyle(.primary)
                        .lineLimit(1)
                        .truncationMode(.tail)

                    EditorialTag(text: L10n.string("news.count", items.count), fallbackTint: presentation.accent)
                }

                Text("dash.trendCardSubtitle".localized)
                    .font(.system(size: 11))
                    .foregroundStyle(.secondary)
                    .lineLimit(1)
                    .truncationMode(.tail)
            }

            Spacer(minLength: 8)

            if items.count > collapsedLimit {
                Button {
                    toggleExpansion()
                } label: {
                    Label(isExpanded ? "news.collapse".localized : L10n.string("news.expand", hiddenCount), systemImage: isExpanded ? "chevron.up" : "chevron.down")
                        .font(.system(size: 11, weight: .medium))
                }
                .buttonStyle(EditorialActionButtonStyle(compact: true))
                .controlSize(.small)
                .tint(presentation.accent)
                .accessibilityLabel(isExpanded ? L10n.string("dash.collapseCard", presentation.title) : L10n.string("dash.expandCard", presentation.title))
            }
        }
        .padding(.bottom, 10)
    }

    private var footerButton: some View {
        Button {
            toggleExpansion()
        } label: {
            HStack(spacing: 4) {
                Image(systemName: isExpanded ? "chevron.up" : "chevron.down")
                    .font(.system(size: 8, weight: .semibold))
                Text(isExpanded ? "news.collapse".localized : "dash.expandAll".localized)
                    .font(.system(size: 11, weight: .medium))
            }
            .frame(maxWidth: .infinity)
        }
        .buttonStyle(EditorialActionButtonStyle(compact: true))
        .controlSize(.small)
        .tint(presentation.accent)
        .padding(.top, 10)
    }

    private var emptyState: some View {
        HStack(spacing: 6) {
            Image(systemName: "exclamationmark.triangle.fill")
                .font(.system(size: 10))
                .foregroundStyle(.secondary)
            Text("dash.noTrendData".localized)
                .font(.system(size: 11))
                .foregroundStyle(.secondary)
            Spacer()
        }
        .padding(.vertical, 10)
        .accessibilityLabel("dash.noTrendData".localized)
    }

    private func toggleExpansion() {
        // The card can hold dozens of rows and sits above the browse
        // waterfall. Animating its height would re-lay out the whole scroll
        // content on every frame; an instant disclosure stays responsive.
        isExpanded.toggle()
    }
}

struct DashboardTrendRow: View {
    let item: NewsItem
    let sourceLabel: String
    let sourceMark: EditorialSourceMark
    let accent: Color
    let rankFallback: Int
    let reduceMotion: Bool

    @Environment(AppSettings.self) private var settings
    @State private var isHovering = false

    private var isRetro: Bool { settings.appTheme == .retroEditorial }

    private var rank: Int {
        item.rank ?? rankFallback
    }

    var body: some View {
        HeroOpenButton(item: item, surface: "dashboardTrend") {
            HStack(alignment: .top, spacing: 10) {
                rankBadge

                VStack(alignment: .leading, spacing: 6) {
                    Text(item.title)
                        .font(.system(size: 13, weight: .medium))
                        .foregroundStyle(.primary)
                        .lineLimit(2)
                        .multilineTextAlignment(.leading)

                    HStack(spacing: 6) {
                        sourcePill

                        if let host = URL(string: item.url)?.host, !host.isEmpty {
                            Text(host)
                                .font(.system(size: 10))
                                .foregroundStyle(.secondary)
                                .lineLimit(1)
                        }
                    }
                }

                Spacer(minLength: 0)

                Image(systemName: "arrow.up.forward")
                    .font(.system(size: 8, weight: .semibold))
                    .foregroundStyle(.tertiary)
                    .opacity(isHovering ? 1 : 0.55)
            }
            .padding(.horizontal, 10)
            .padding(.vertical, 10)
            .background(rowBackground)
            .contentShape(rowShape)
        }
        .accessibilityElement(children: .ignore)
        .accessibilityLabel(accessibilityLabel)
        .accessibilityHint("news.openInBrowser".localized)
        .accessibilityValue(sourceLabel)
        .onHover { hovering in
            if reduceMotion {
                isHovering = hovering
            } else {
                withAnimation(.easeInOut(duration: 0.15)) {
                    isHovering = hovering
                }
            }
        }
    }

    private var rankBadge: some View {
        Text("\(rank)")
            .font(.system(size: 11, weight: .bold, design: .monospaced))
            .foregroundStyle(rank <= 3 ? .white : accent)
            .frame(width: 22, height: 22)
            .background(rank <= 3 ? rankColor(rank) : accent.opacity(0.12))
            .editorialClipShape(cornerRadius: 11)
            .accessibilityHidden(true)
    }

    private var sourcePill: some View {
        HStack(spacing: 4) {
            EditorialSourceBadge(
                mark: sourceMark,
                fallbackTint: accent,
                size: 17
            )
            Text(sourceLabel)
                .font(.system(size: 10, weight: isRetro ? .black : .medium, design: isRetro ? .serif : .default))
        }
            .foregroundStyle(accent)
            .padding(.horizontal, isRetro ? 4 : 6)
            .padding(.vertical, isRetro ? 3 : 2)
            .background(accent.opacity(0.12))
            .editorialClipShape(cornerRadius: 20)
            .accessibilityHidden(true)
    }

    private var rowBackground: some View {
        rowShape
            .fill(isHovering ? accent.opacity(0.07) : Color.clear)
            .overlay {
                rowShape.stroke(isHovering ? accent.opacity(0.16) : .clear, lineWidth: 1)
            }
    }

    private var rowShape: EditorialSurfaceShape {
        EditorialSurfaceShape(cornerRadius: 12, isRetro: isRetro)
    }

    private var accessibilityLabel: String {
        if let rank = item.rank {
            return L10n.string("dash.trendRankAccessibility", sourceLabel, rank, item.displayTitle)
        }
        return "\(sourceLabel)，\(item.displayTitle)"
    }

    private func rankColor(_ rank: Int) -> Color {
        if isRetro {
            return rank <= 3 ? RetroEditorialTokens.brick : RetroEditorialTokens.ink
        }
        switch rank {
        case 1: return .red
        case 2: return .orange
        case 3: return .yellow
        default: return accent
        }
    }
}

struct DashboardTrendPresentation {
    let title: String
    let mark: EditorialSourceMark
    let accent: Color

    init(for source: NewsSource) {
        switch source {
        case .weibo:
            title = "source.weibo".localized
            mark = .weibo
            accent = .orange
        case .bilibili:
            title = "source.bilibili".localized
            mark = .bilibili
            accent = .pink
        case let .rss(name, _):
            title = name
            mark = .rss
            accent = DashboardPalette.tint(for: name)
        }
    }
}

struct DashboardRSSSourceCard: View {
    let source: NewsSource
    let orchestrator: NewsOrchestrator
    let sourceFilter: DashboardSourceFilter
    let searchQuery: String?
    let hasAnyFilter: Bool
    let isExpanded: Bool
    let onRefresh: () -> Void
    let onToggleExpansion: () -> Void
    /// Width of the source card itself, before its 14 pt content inset.
    let layoutWidth: CGFloat

    /// Only this card reads its own slice of the orchestrator, so a refresh of
    /// another source no longer rebuilds every card in the list.
    private var allItems: [NewsItem] {
        orchestrator.rssItemsMap[source.id] ?? []
    }

    private var items: [NewsItem] {
        guard sourceFilter.matches(source) else { return [] }
        guard let searchQuery else { return allItems }
        return allItems.filter { DashboardSearch.matches($0, query: searchQuery) }
    }

    private var state: SourceLoadState {
        orchestrator.sourceStates[source.id] ?? .idle
    }

    private var sourceTint: Color {
        DashboardPalette.tint(for: source.displayName)
    }

    private var stateLabel: String {
        switch state {
        case .idle: return "dash.source.idle".localized
        case .loading: return "dash.source.loading".localized
        case .loaded: return "dash.source.loaded".localized
        case .failed: return "dash.source.failed".localized
        }
    }

    private var stateTint: Color {
        switch state {
        case .idle: return .secondary
        case .loading: return .blue
        case .loaded: return .green
        case .failed: return .orange
        }
    }

    private var isRefreshing: Bool {
        if case .loading = state { return true }
        return false
    }

    var body: some View {
        if sourceFilter.matches(source) && (!items.isEmpty || !hasAnyFilter) {
            VStack(alignment: .leading, spacing: 12) {
                header

                if isExpanded {
                    DashboardAdaptiveRSSMasonryFeed(
                        items: items,
                        layoutWidth: layoutWidth,
                        title: source.displayName,
                        state: state,
                        showsHeader: false,
                        maxRenderedItems: 40
                    )
                }
            }
            .padding(14)
            .newsCardSurface(rotation: -0.1)
            .frame(maxWidth: .infinity, alignment: .leading)
        }
    }

    private var header: some View {
        HStack(alignment: .center, spacing: 10) {
            EditorialSourceBadge(
                mark: .rss,
                fallbackTint: sourceTint,
                size: 30,
                rotation: -1.5
            )

            VStack(alignment: .leading, spacing: 2) {
                HStack(spacing: 6) {
                    Text(source.displayName)
                        .editorialHeading(size: 14)
                        .foregroundStyle(.primary)
                        .lineLimit(1)
                        .truncationMode(.tail)

                    EditorialTag(text: L10n.string("news.count", items.count), fallbackTint: sourceTint)

                    EditorialTag(text: stateLabel, fallbackTint: stateTint)
                }

                Text("dash.waterfallSubtitle".localized)
                    .font(.system(size: 11))
                    .foregroundStyle(.secondary)
                    .lineLimit(1)
                    .truncationMode(.tail)
            }

            Spacer(minLength: 8)

            Button(action: onRefresh) {
                if isRefreshing {
                    ProgressView()
                        .controlSize(.small)
                        .frame(width: 13, height: 13)
                } else {
                    Image(systemName: "arrow.clockwise")
                }
            }
            .buttonStyle(EditorialActionButtonStyle(compact: true))
            .controlSize(.small)
            .tint(sourceTint)
            .disabled(isRefreshing)
            .help("刷新 \(source.displayName)")
            .accessibilityLabel("刷新 \(source.displayName)")

            Button {
                toggleExpansion()
            } label: {
                Label(isExpanded ? "收起" : "展开", systemImage: isExpanded ? "chevron.up" : "chevron.down")
                    .font(.system(size: 11, weight: .medium))
            }
            .buttonStyle(EditorialActionButtonStyle(compact: true))
            .controlSize(.small)
            .tint(sourceTint)
            .accessibilityLabel(isExpanded ? "收起 \(source.displayName)" : "展开 \(source.displayName)")
        }
    }

    private func toggleExpansion() {
        // Expanding inserts a masonry feed of up to forty cards. Animating
        // that height re-lays out the feed on every frame; a single instant
        // layout pass keeps the browse page responsive.
        onToggleExpansion()
    }
}

// MARK: - Dashboard RSS Masonry Feed

/// Shared dashboard geometry. Keeping these here prevents the sidebar, the
/// feed gap and the masonry card from drifting apart in separate files.
enum DashboardLayoutMetrics {
    static let layoutBreakpoint: CGFloat = 960
    static let sidebarWidth: CGFloat = 336
    static let sidebarGap: CGFloat = 20
    static let rssContentInset: CGFloat = 28
    static let cardTextInset: CGFloat = 24
    static let cardMinTextWidth: CGFloat = 40
    static let cardTextBaseHeight: CGFloat = 24 + 10 + 14
    static let cardTitleLineHeight: CGFloat = 17
    static let cardImageHeight: CGFloat = 128
}

struct RSSMasonryPlan {
    let columnCount: Int
    let columnWidth: CGFloat
    let columns: [[Int]]
}

struct DashboardAdaptiveRSSMasonryFeed: View {
    let items: [NewsItem]
    /// Width of the slot this feed sits in, including the 28 pt inset its
    /// source card applies. The inset narrows the cards but never changes the
    /// column count, so the RSS feed and the recommendation feed switch
    /// columns at exactly the same dashboard width.
    let layoutWidth: CGFloat
    static let contentInset: CGFloat = DashboardLayoutMetrics.rssContentInset
    var title: String = "RSS 订阅"
    var state: SourceLoadState = .idle
    var showsHeader: Bool = true
    /// Upper bound on rendered cards for the dashboard overview. A feed can
    /// hold hundreds of entries; laying all of them out is what made width
    /// changes and first paint expensive. `nil` renders everything.
    var maxRenderedItems: Int? = nil

    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    @Environment(\.accessibilityVoiceOverEnabled) private var voiceOverEnabled
    @Environment(\.displayScale) private var displayScale
    @State private var cachedSourceSummaries: [(name: String, count: Int)] = []
    @State private var revealedLimit: Int?
    @State private var measuredWidth: CGFloat = 0

    private var effectiveLayoutWidth: CGFloat {
        guard measuredWidth.isFinite, measuredWidth > 1 else { return layoutWidth }
        // `layoutWidth` includes the 28 pt card inset that `plan` subtracts;
        // the measured HStack lives inside that inset, so add it back before
        // taking the smaller of the hint and reality.
        return min(layoutWidth, measuredWidth + Self.contentInset)
    }

    /// Pure layout plan, also used by tests to lock the shared column rule.
    static func plan(
        for items: [NewsItem],
        width: CGFloat,
        prefersSingleColumn: Bool
    ) -> RSSMasonryPlan {
        let slotWidth = max(1, width.isFinite ? width : 1)
        let count = prefersSingleColumn
            ? 1
            : WaterfallLayout.columnCount(for: slotWidth)
        let cardWidth = max(1, slotWidth - contentInset)
        let columnWidth = WaterfallLayout.columnWidth(for: cardWidth, columns: count)
        let key = WaterfallPlanKey(
            model: .rss,
            entries: items.map { item in
                WaterfallPlanKey.Entry(
                    id: item.id,
                    title: item.displayTitle,
                    hasImage: item.imageURL.flatMap(URL.init(string:)) != nil
                )
            },
            columnCount: count,
            columnWidth: columnWidth
        )
        let columns = WaterfallPlanCache.shared.plan(for: key) {
            let heights = items.map {
                estimatedHeight(for: $0, columnWidth: key.columnWidth)
            }
            return WaterfallLayout.distribute(entryHeights: heights, columnCount: count)
        }
        return RSSMasonryPlan(columnCount: count, columnWidth: columnWidth, columns: columns)
    }

    /// Rough card height for column balancing. Exact heights are measured by
    /// SwiftUI; this only has to rank cards against each other.
    private static func estimatedHeight(for item: NewsItem, columnWidth: CGFloat) -> CGFloat {
        let hasImage = item.imageURL.flatMap(URL.init(string:)) != nil
        let lines = CGFloat(WaterfallLayout.estimatedTitleLines(
            item.displayTitle,
            availableWidth: max(DashboardLayoutMetrics.cardMinTextWidth, columnWidth - DashboardLayoutMetrics.cardTextInset),
            maxLines: hasImage ? 3 : 4
        ))
        let textCard = DashboardLayoutMetrics.cardTextBaseHeight
            + DashboardLayoutMetrics.cardTitleLineHeight * lines
        return hasImage ? textCard + DashboardLayoutMetrics.cardImageHeight : textCard
    }

    private var masonry: some View {
        // One slice for the plan and every column; `renderedItems` used to be
        // rebuilt once per column and again for the plan.
        let items = renderedItems
        let plan = Self.plan(
            for: items,
            width: effectiveLayoutWidth,
            prefersSingleColumn: voiceOverEnabled
        )
        // The cover fills the column at its full width, so the column width is
        // the slot the decode has to satisfy. Computing it once per plan keeps
        // the whole column on a single cache identity instead of asking the
        // cache again for every card.
        let thumbnailPixelSize = ImageCache.pixelSize(
            forPoints: plan.columnWidth,
            displayScale: displayScale
        )
        return HStack(alignment: .top, spacing: WaterfallLayout.columnSpacing) {
            ForEach(Array(plan.columns.enumerated()), id: \.offset) { _, indexes in
                LazyVStack(spacing: WaterfallLayout.cardSpacing) {
                    ForEach(indexes.map { items[$0] }) { item in
                        DashboardRSSMasonryCard(
                            item: item,
                            reduceMotion: reduceMotion,
                            maxPixelSize: thumbnailPixelSize
                        )
                        .frame(width: plan.columnWidth, alignment: .top)
                    }
                }
                .frame(width: plan.columnWidth, alignment: .topLeading)
            }
        }
        .frame(maxWidth: .infinity, alignment: .leading)
        .onGeometryChange(for: CGFloat.self) { proxy in
            proxy.size.width
        } action: { newWidth in
            guard newWidth > 1, abs(newWidth - measuredWidth) > 0.5 else { return }
            measuredWidth = newWidth
        }
    }

    private var sourceSummaries: [(name: String, count: Int)] {
        cachedSourceSummaries
    }

    private var renderedItems: [NewsItem] {
        guard let maxRenderedItems else { return items }
        let limit = revealedLimit ?? maxRenderedItems
        guard items.count > limit else { return items }
        return Array(items.prefix(limit))
    }

    private var remainingItemCount: Int {
        guard let maxRenderedItems else { return 0 }
        let limit = revealedLimit ?? maxRenderedItems
        return max(0, items.count - limit)
    }

    private var statusMessage: String? {
        switch state {
        case .idle:
            return items.isEmpty ? "dash.noRSSContent".localized : nil
        case .loading:
            return items.isEmpty ? "dash.rssLoading".localized : "dash.rssLoadingCache".localized
        case .loaded:
            return items.isEmpty ? "dash.noRSSContent".localized : nil
        case .failed(let message):
            return items.isEmpty ? message : nil
        }
    }

    private var statusSymbol: String {
        switch state {
        case .idle: return "tray"
        case .loading: return "arrow.triangle.2.circlepath"
        case .loaded: return "tray"
        case .failed: return "exclamationmark.triangle.fill"
        }
    }

    private var statusTint: Color {
        switch state {
        case .idle, .loaded: return .secondary
        case .loading: return .blue
        case .failed: return .orange
        }
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 12) {
            if showsHeader {
                header
            }

            if items.isEmpty {
                emptyState
            } else {
                if case .loading = state {
                    banner(message: "dash.rssLoadingCache".localized, symbol: "arrow.triangle.2.circlepath", tint: .blue)
                } else if case .failed(let message) = state {
                    banner(message: message, symbol: "exclamationmark.triangle.fill", tint: .orange)
                }

                masonry

                if remainingItemCount > 0, let maxRenderedItems {
                    Button {
                        revealedLimit = (revealedLimit ?? maxRenderedItems) + maxRenderedItems
                    } label: {
                        HStack(spacing: 4) {
                            Image(systemName: "chevron.down")
                                .font(.system(size: 8, weight: .semibold))
                            Text("再显示 \(min(maxRenderedItems, remainingItemCount)) 条 · 共 \(items.count) 条")
                                .font(.system(size: 11, weight: .medium))
                        }
                        .frame(maxWidth: .infinity)
                    }
                    .buttonStyle(EditorialActionButtonStyle(compact: true))
                    .controlSize(.small)
                }
            }
        }
        .frame(maxWidth: .infinity, alignment: .leading)
        .onAppear { refreshCachedSourceSummaries() }
        .onChange(of: items) { _, newItems in
            refreshCachedSourceSummaries()
        }
    }

    private func refreshCachedSourceSummaries() {
        var order: [String] = []
        var counts: [String: Int] = [:]

        for item in items {
            let name = item.source.displayName
            if counts[name] == nil {
                order.append(name)
            }
            counts[name, default: 0] += 1
        }

        cachedSourceSummaries = order.map { ($0, counts[$0, default: 0]) }
    }

    private var header: some View {
        HStack(alignment: .center, spacing: 10) {
            EditorialSourceBadge(
                mark: .rss,
                fallbackTint: .blue,
                size: 30,
                rotation: 1
            )

            VStack(alignment: .leading, spacing: 2) {
                Text(title)
                    .font(.system(size: 14, weight: .semibold))
                    .foregroundStyle(.primary)
                    .lineLimit(1)
                    .truncationMode(.tail)

                HStack(spacing: 6) {
                    Text("\(items.count) 条 RSS 内容")
                        .font(.system(size: 11))
                        .foregroundStyle(.secondary)

                    if !sourceSummaries.isEmpty {
                        Text("·")
                            .foregroundStyle(.tertiary)

                        Text(sourceSummaries.map { $0.name }.joined(separator: " / "))
                            .font(.system(size: 10))
                            .foregroundStyle(.tertiary)
                            .lineLimit(1)
                            .truncationMode(.tail)
                    }
                }
            }

            Spacer(minLength: 0)

            EditorialTag(text: "自适应", fallbackTint: .secondary)
                .accessibilityLabel("自适应布局")
        }
    }

    private var emptyState: some View {
        banner(
            message: statusMessage ?? "dash.noRSSContent".localized,
            symbol: statusSymbol,
            tint: statusTint
        )
    }

    private func banner(message: String, symbol: String, tint: Color) -> some View {
        HStack(spacing: 6) {
            Image(systemName: symbol)
                .font(.system(size: 10))
                .foregroundStyle(tint)
            Text(message)
                .font(.system(size: 11))
                .foregroundStyle(.secondary)
                .lineLimit(2)
                .truncationMode(.tail)
            Spacer()
        }
        .padding(.vertical, 10)
        .accessibilityLabel(message)
    }
}

private struct DashboardRSSMasonryCard: View {
    let item: NewsItem
    let reduceMotion: Bool
    /// Decoded thumbnail max pixel dimension for this card's column width; see
    /// `ImageCache.pixelSize(forPoints:displayScale:)`. Part of both the task
    /// and the cache identity so a wider column never reuses a blurrier decode.
    let maxPixelSize: Int

    @Environment(\.accessibilityReduceMotion) private var environmentReduceMotion
    @Environment(AppSettings.self) private var settings
    @State private var imagePhase: DashboardRemoteImagePhase = .idle
    /// URL the bitmap in `imagePhase` belongs to. `NewsItem.id` is built from
    /// the article URL, so the same card keeps its state when a refresh swaps
    /// `imageURL`; only a bitmap whose URL still matches may be shown.
    @State private var displayedImageURL: String?
    @State private var isHovering = false

    private var isRetro: Bool { settings.appTheme == .retroEditorial }

    private var sourceTint: Color {
        DashboardPalette.tint(for: item.source.displayName)
    }

    private var effectiveReduceMotion: Bool {
        reduceMotion || environmentReduceMotion
    }

    private var hasRemoteImage: Bool {
        item.imageURL.flatMap(URL.init(string:)) != nil
    }

    private var imageRequestKey: String {
        "\(item.imageURL ?? "")|px-\(maxPixelSize)"
    }

    private var headerBackground: Color {
        sourceTint.opacity(0.12)
    }

    var body: some View {
        HeroOpenButton(item: item, surface: "dashboardRSS") {
            cardContent
            .frame(minWidth: 0, maxWidth: .infinity, alignment: .leading)
            .fixedSize(horizontal: false, vertical: true)
            .newsCardSurface(cornerRadius: 16, rotation: 0.12, isHovering: isHovering)
        }
        .accessibilityElement(children: .ignore)
        .accessibilityLabel(item.displayTitle)
        .accessibilityValue(item.source.displayName)
        .accessibilityHint("news.openInBrowser".localized)
        .onHover { hovering in
            if effectiveReduceMotion {
                isHovering = hovering
            } else {
                withAnimation(.easeInOut(duration: 0.15)) {
                    isHovering = hovering
                }
            }
        }
    }

    @ViewBuilder
    private var cardContent: some View {
        if hasRemoteImage {
            imageCardContent
        } else {
            textCardContent
        }
    }

    private var imageCardContent: some View {
        VStack(alignment: .leading, spacing: 0) {
            imageHeader

            VStack(alignment: .leading, spacing: 8) {
                Text(item.displayTitle)
                    .font(.system(size: 13, weight: .medium))
                    .foregroundStyle(.primary)
                    .lineLimit(3)
                    .multilineTextAlignment(.leading)

                footerMeta
            }
            .padding(12)
        }
        .task(id: imageRequestKey) {
            await loadImage()
        }
    }

    private var textCardContent: some View {
        VStack(alignment: .leading, spacing: 10) {
            Text(item.displayTitle)
                .font(.system(size: 13, weight: .medium))
                .foregroundStyle(.primary)
                .lineLimit(4)
                .multilineTextAlignment(.leading)

            footerMeta
        }
        .padding(12)
    }

    private var imageHeader: some View {
        ZStack(alignment: .topLeading) {
            headerBackground

            if case .loaded(let image) = imagePhase, displayedImageURL == item.imageURL {
                Image(nsImage: image)
                    .resizable()
                    .aspectRatio(contentMode: .fill)
                    .editorialArchiveImage()
                    .frame(maxWidth: .infinity)
                    .frame(height: 120)
                    .clipped()
                    .transition(effectiveReduceMotion ? .identity : .opacity)
            } else {
                headerPlaceholder
                    .frame(height: 120)
            }

            LinearGradient(
                colors: [Color.black.opacity(0.18), Color.black.opacity(0.03), Color.clear],
                startPoint: .top,
                endPoint: .bottom
            )
            .allowsHitTesting(false)
            .frame(maxWidth: .infinity)
            .frame(height: 120)

            sourceBadge
                .padding(10)
        }
        .frame(maxWidth: .infinity)
        .frame(height: 120)
        .clipped()
    }

    private var headerPlaceholder: some View {
        ZStack {
            RoundedRectangle(cornerRadius: 0, style: .continuous)
                .fill(headerBackground)

            if case .loading = imagePhase {
                ProgressView()
                    .controlSize(.small)
            } else {
                VStack(spacing: 6) {
                    Image(systemName: "photo")
                        .font(.system(size: 18, weight: .semibold))
                        .foregroundStyle(sourceTint)
                    Text("RSS 图像")
                        .font(.system(size: 11, weight: .medium))
                        .foregroundStyle(.secondary)
                }
            }
        }
        .frame(maxWidth: .infinity, maxHeight: .infinity)
    }

    private var sourceBadge: some View {
        HStack(spacing: 4) {
            EditorialSourceBadge(
                mark: sourceMark,
                fallbackTint: sourceTint,
                size: 16
            )
            Text(item.source.displayName)
                .font(.system(size: 10, weight: isRetro ? .black : .medium, design: isRetro ? .serif : .default))
                .lineLimit(1)
        }
        .foregroundStyle(sourceTint)
        .padding(.horizontal, 7)
        .padding(.vertical, 3)
        .background(Color(nsColor: .windowBackgroundColor).opacity(0.88))
        .editorialClipShape(cornerRadius: 20)
        .accessibilityHidden(true)
    }

    private var footerMeta: some View {
        HStack(alignment: .center, spacing: 6) {
            if hasRemoteImage {
                Text("阅读原文")
                    .font(.system(size: 10, weight: .medium))
                    .foregroundStyle(.secondary)
            } else {
                sourceBadge
            }

            Spacer(minLength: 0)

            Image(systemName: "arrow.up.forward")
                .font(.system(size: 8, weight: .semibold))
                .foregroundStyle(.tertiary)
                .opacity(isHovering ? 1 : 0.55)
        }
        .frame(maxWidth: .infinity, alignment: .leading)
    }

    private var sourceMark: EditorialSourceMark {
        switch item.source {
        case .weibo: return .weibo
        case .bilibili: return .bilibili
        case .rss: return .rss
        }
    }

    private func loadImage() async {
        guard let urlString = item.imageURL, let url = URL(string: urlString) else {
            imagePhase = .idle
            return
        }

        // A resize can move the column into a new pixel bucket. Keep the bitmap
        // already on screen until the sharper decode arrives: dropping back to
        // the placeholder would flash a whole column during a live resize. Only
        // a bitmap decoded for this same URL may be kept; a swapped image URL
        // starts from the placeholder so a stale cover is never shown.
        let keepsCurrentImage: Bool
        if case .loaded = imagePhase, displayedImageURL == urlString {
            keepsCurrentImage = true
        } else {
            keepsCurrentImage = false
            imagePhase = .loading
        }
        let loadedImage = await ImageCache.shared.image(for: url, maxPixelSize: maxPixelSize)
        guard !Task.isCancelled else { return }

        if let loadedImage {
            displayedImageURL = urlString
            if effectiveReduceMotion {
                imagePhase = .loaded(loadedImage)
            } else {
                withAnimation(.easeInOut(duration: 0.18)) {
                    imagePhase = .loaded(loadedImage)
                }
            }
        } else if keepsCurrentImage {
            // The new bucket failed but the bitmap on screen was decoded for
            // this URL, so keep it rather than reverting to the error state.
        } else {
            imagePhase = .failed
        }
    }
}

private enum DashboardRemoteImagePhase {
    case idle
    case loading
    case loaded(NSImage)
    case failed
}

enum DashboardPalette {
    private static let colors: [Color] = [.blue, .purple, .teal, .green, .orange, .pink, .indigo, .cyan]

    static func tint(for key: String) -> Color {
        let seed = key.unicodeScalars.reduce(0) { partial, scalar in
            partial &* 31 &+ Int(scalar.value)
        }
        let index = (seed & 0x7fffffff) % colors.count
        return colors[index]
    }
}

#Preview("Dashboard Hot Trend Cards") {
    VStack(spacing: 14) {
        DashboardHotTrendCard(
            source: .weibo,
            items: [
                NewsItem(title: "微博热搜一号", url: "https://example.com/weibo-1", source: .weibo, rank: 1),
                NewsItem(title: "微博热搜二号", url: "https://example.com/weibo-2", source: .weibo, rank: 2),
                NewsItem(title: "微博热搜三号", url: "https://example.com/weibo-3", source: .weibo, rank: 3),
                NewsItem(title: "微博热搜四号", url: "https://example.com/weibo-4", source: .weibo, rank: 4),
                NewsItem(title: "微博热搜五号", url: "https://example.com/weibo-5", source: .weibo, rank: 5),
                NewsItem(title: "微博热搜六号", url: "https://example.com/weibo-6", source: .weibo, rank: 6)
            ]
        )

        DashboardHotTrendCard(
            source: .bilibili,
            items: [
                NewsItem(title: "B站热搜一号", url: "https://example.com/bili-1", source: .bilibili, rank: 1),
                NewsItem(title: "B站热搜二号", url: "https://example.com/bili-2", source: .bilibili, rank: 2),
                NewsItem(title: "B站热搜三号", url: "https://example.com/bili-3", source: .bilibili, rank: 3)
            ]
        )
    }
    .padding(16)
    .frame(width: 420)
    .background(.regularMaterial)
    .environment(AppSettings())
    .adaptiveColorScheme()
}

#Preview("Dashboard RSS Feed") {
    DashboardAdaptiveRSSMasonryFeed(
        items: [
            NewsItem(title: "苹果发布新系统视觉规范，Dashboard 组件值得一看", url: "https://example.com/rss-1", source: .rss(name: "科技日报", url: "https://example.com/feed-1")),
            NewsItem(title: "本地新闻：SwiftUI 在 macOS 15 上的布局技巧", url: "https://example.com/rss-2", source: .rss(name: "开发者周刊", url: "https://example.com/feed-2")),
            NewsItem(title: "RSS 订阅源更新：产品设计案例集合", url: "https://example.com/rss-3", source: .rss(name: "设计周报", url: "https://example.com/feed-3")),
            NewsItem(title: "一篇较长的标题用于测试两列自适应 masonry 布局是否稳定", url: "https://example.com/rss-4", source: .rss(name: "长文精选", url: "https://example.com/feed-4")),
            NewsItem(title: "保持懒加载与卡片高度平衡", url: "https://example.com/rss-5", source: .rss(name: "架构笔记", url: "https://example.com/feed-5")),
            NewsItem(title: "单列回退在窄宽度下依然应当保持可读性", url: "https://example.com/rss-6", source: .rss(name: "产品观察", url: "https://example.com/feed-6"))
        ],
        // 760 preview width minus the preview's 32 pt padding, plus the 28 pt
        // source-card inset the feed reserves internally.
        layoutWidth: 756
    )
    .padding(16)
    .frame(width: 760)
    .background(.regularMaterial)
    .environment(AppSettings())
    .adaptiveColorScheme()
}

#Preview("Dashboard RSS Width Stress") {
    DashboardAdaptiveRSSMasonryFeed(
        items: [
            NewsItem(title: "这是一个非常长的中文标题用于测试窄宽度下的自适应瀑布流卡片是否会错误吞掉列间距并挤压相邻内容", url: "https://example.com/stress-cjk", source: .rss(name: "宽度压力测试", url: "https://example.com/feed-stress")),
            NewsItem(title: "ThisIsAnExtremelyLongUnbrokenLatinTitleForWidthStressTestingWithoutAnySpacesOrHyphenation0123456789", url: "https://example.com/stress-latin", source: .rss(name: "Width Lab", url: "https://example.com/feed-width"), imageURL: "file:///nonexistent-preview-image-1.jpg"),
            NewsItem(title: "混合 URL 样式标题 https://news.example.com/path/to/article?foo=bar&baz=qux 以及更多尾部文本来继续压测", url: "https://example.com/stress-mixed", source: .rss(name: "URL 混排", url: "https://example.com/feed-mixed")),
            NewsItem(title: "卡片图文双路径都要覆盖：图像卡片路径与纯文本卡片路径在同一窄宽度中都应稳定", url: "https://example.com/stress-image", source: .rss(name: "图文回归", url: "https://example.com/feed-image"), imageURL: "file:///nonexistent-preview-image-2.jpg")
        ],
        layoutWidth: 532
    )
    .padding(16)
    .frame(width: 536)
    .background(.regularMaterial)
    .environment(AppSettings())
    .adaptiveColorScheme()
}
