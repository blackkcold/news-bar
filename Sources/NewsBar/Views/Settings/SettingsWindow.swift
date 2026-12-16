import SwiftUI

/// The eight settings groups. A group is a place a person would look for a
/// thing, not a subsystem: the RSS sources, the interest profile and the
/// cleanup actions used to be scattered across three tabs.
enum SettingsPane: String, CaseIterable, Identifiable {
    case general
    case reading
    case ai
    case notifications
    case weiboMonitor
    case privacy
    case advanced
    case about

    var id: String { rawValue }

    /// Short form for the sidebar.
    var titleKey: String { "settings.group.\(rawValue)" }

    /// Long form for the pane masthead.
    var headingKey: String {
        switch self {
        case .general: return "settings.general"
        case .reading: return "settings.rss"
        case .ai: return "settings.ai"
        case .notifications: return "settings.reminder"
        case .weiboMonitor: return "settings.weiboMonitor"
        case .privacy: return "settings.group.privacy"
        case .advanced: return "settings.group.advanced"
        case .about: return "settings.about"
        }
    }

    var subtitleKey: String {
        switch self {
        case .general: return "settings.general.subtitle"
        case .reading: return "settings.rss.subtitle"
        case .ai: return "settings.ai.subtitle"
        case .notifications: return "settings.reminder.subtitle"
        case .weiboMonitor: return "settings.weiboMonitor.subtitle"
        case .privacy: return "settings.privacy.subtitle"
        case .advanced: return "settings.advanced.subtitle"
        case .about: return "settings.about.subtitle"
        }
    }

    var symbol: String {
        switch self {
        case .general: return "gearshape"
        case .reading: return "antenna.radiowaves.left.and.right"
        case .ai: return "sparkles"
        case .notifications: return "bell.fill"
        case .weiboMonitor: return "binoculars"
        case .privacy: return "lock.shield"
        case .advanced: return "wrench.and.screwdriver"
        case .about: return "info.circle"
        }
    }
}

struct SettingsWindow: View {
    @Environment(AppSettings.self) private var settings
    @State private var paneSelection: SettingsPaneSelection
    /// Owned by `AppDelegate` in the app and handed to the AppKit toolbar item,
    /// so the button and the columns always agree. The default instance keeps
    /// previews and the rendering tests self-contained.
    private let sidebarState: SettingsSidebarState
    private let weiboMonitor: WeiboMonitorViewModel?
    private let updater: SparkleUpdater?
    private let renderSnapshot: SettingsPaneRenderSnapshot?
    @State private var requestedAIPage: AITab.Page

    init(
        initialPane: SettingsPane = .general,
        paneSelection: SettingsPaneSelection? = nil,
        sidebarState: SettingsSidebarState = SettingsSidebarState(),
        weiboMonitor: WeiboMonitorViewModel? = nil,
        updater: SparkleUpdater? = nil,
        renderSnapshot: SettingsPaneRenderSnapshot? = nil,
        initialAIPage: AITab.Page = .connection
    ) {
        _paneSelection = State(initialValue: paneSelection ?? SettingsPaneSelection(initialPane: initialPane))
        _requestedAIPage = State(initialValue: initialAIPage)
        self.sidebarState = sidebarState
        self.weiboMonitor = weiboMonitor
        self.updater = updater
        self.renderSnapshot = renderSnapshot
    }

    var body: some View {
        Group {
            if isRetro {
                legacyShell
            } else {
                splitShell
            }
        }
        .frame(minWidth: 780, minHeight: 580)
        .adaptiveColorScheme(forcing: isRetro ? .light : nil)
        .appThemeSurface()
        // The retro skin has no split view, so the toolbar item has nothing to
        // toggle there. Disable it instead of leaving a dead control.
        .onChange(of: isRetro, initial: true) { _, retro in
            sidebarState.isCollapsible = !retro
            sidebarState.onChange?()
        }
        // Rebuild after a language change so every `.localized` label refreshes.
        .id(settings.appLanguage)
        .onReceive(NotificationCenter.default.publisher(for: .switchToWeiboMonitor)) { _ in
            paneSelection.select(.weiboMonitor)
        }
        .onReceive(NotificationCenter.default.publisher(for: .switchToAITab)) { _ in
            if presentedPane != .ai {
                requestedAIPage = .connection
            }
            paneSelection.select(.ai)
        }
        .onReceive(NotificationCenter.default.publisher(for: .switchToAIPage)) { notification in
            if let raw = notification.object as? String,
               let target = AITab.Page(rawValue: raw) {
                requestedAIPage = target
                paneSelection.select(.ai)
            }
        }
        .onReceive(NotificationCenter.default.publisher(for: .switchToReminder)) { _ in
            paneSelection.select(.notifications)
        }
        .onReceive(NotificationCenter.default.publisher(for: .switchToRSSTab)) { _ in
            paneSelection.select(.reading)
        }
        .onReceive(NotificationCenter.default.publisher(for: .switchToInterestSettings)) { _ in
            paneSelection.select(.privacy)
        }
    }

    /// The retro paper theme keeps its existing two-column shell: the paper
    /// surface and hard rules are part of the skin, and a floating system
    /// sidebar would fight it.
    private var legacyShell: some View {
        HStack(spacing: 0) {
            sidebar
                .frame(width: 194)

            Divider()

            detail
        }
    }

    /// The modern theme lets NavigationSplitView provide the floating sidebar,
    /// its material and its selection behavior.
    private var splitShell: some View {
        NavigationSplitView(columnVisibility: Binding(
            get: { sidebarState.visibility },
            set: { sidebarState.visibility = $0 }
        )) {
            sidebar
                .navigationSplitViewColumnWidth(min: 180, ideal: 194, max: 230)
                // Load-bearing: the removal must sit on the sidebar content, not
                // on the window root. With the default item suppressed SwiftUI
                // leaves the window toolbar to AppKit, which is what keeps the
                // button at one fixed spot; at root scope it still installs the
                // item and hops it between the sidebar and detail toolbars.
                .toolbar(removing: .sidebarToggle)
        } detail: {
            detail
        }
        .navigationSplitViewStyle(.balanced)
    }

    // MARK: - Sidebar

    private var sidebar: some View {
        VStack(alignment: .leading, spacing: 0) {
            brand
            List(selection: selection) {
                ForEach(SettingsPane.allCases) { item in
                    Label(L10n.string(item.titleKey), systemImage: item.symbol)
                        .font(.system(size: 12.5))
                        .padding(.vertical, 2)
                        .accessibilityIdentifier("settings.sidebar.\(item.rawValue)")
                        .accessibilityAddTraits(selectedPane == item ? .isSelected : [])
                        .tag(item)
                }
            }
            .listStyle(.sidebar)
            // The host provides the background: the native sidebar material in
            // the modern theme, the paper surface in the retro theme. Hiding the
            // List's own background lets that surface show through instead of
            // painting a second, opaque column on top of it.
            .scrollContentBackground(.hidden)
        }
        .background {
            if isRetro {
                RetroEditorialTokens.raisedPaper
            }
        }
        // NavigationSplitView proposes the sidebar column size; the VStack must
        // accept it so the brand and the List are not compressed to zero height.
        .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .topLeading)
    }

    private var selectedPane: SettingsPane { paneSelection.selectedPane }

    private var presentedPane: SettingsPane { paneSelection.presentedPane }

    private var isRetro: Bool {
        settings.appTheme == .retroEditorial
    }

    private var selection: Binding<SettingsPane?> {
        Binding(
            get: { paneSelection.selectedPane },
            set: { if let next = $0 { paneSelection.select(next) } }
        )
    }

    private var brand: some View {
        HStack(spacing: 8) {
            EditorialSymbolBadge(
                symbol: "newspaper.fill",
                fallbackTint: RetroEditorialTokens.brick,
                size: 26,
                rotation: -2
            )

            VStack(alignment: .leading, spacing: 0) {
                Text("NewsBar")
                    .editorialHeading(size: 14)
                    .lineLimit(1)
                Text("v\(AppVersion.current)")
                    .font(.system(size: 9))
                    .foregroundStyle(.secondary)
                    .lineLimit(1)
            }

            Spacer(minLength: 0)
        }
        .padding(.horizontal, 12)
        .padding(.top, 14)
        .padding(.bottom, 6)
        .accessibilityElement(children: .combine)
    }

    // MARK: - Detail

    private var detail: some View {
        VStack(spacing: 0) {
            paneHeader

            content
                .id(presentedPane)
                .onAppear { renderSnapshot?.recordContent(for: presentedPane) }
                .onChange(of: presentedPane, initial: true) { _, selectedPane in
                    renderSnapshot?.recordContent(for: selectedPane)
                }
                .accessibilityIdentifier("settings.pane.content.\(presentedPane.rawValue)")
                .frame(maxWidth: .infinity, maxHeight: .infinity)
        }
    }

    @ViewBuilder
    private var content: some View {
        switch presentedPane {
        case .general: GeneralTab(updater: updater)
        case .reading: RSSTab()
        case .ai: AITab(pageBinding: $requestedAIPage)
        case .notifications: ReminderTab()
        case .weiboMonitor: WeiboMonitorTab(monitor: weiboMonitor)
        case .privacy: PrivacyTab()
        case .advanced: AdvancedTab()
        case .about: AboutTab()
        }
    }

    private var paneHeader: some View {
        HStack(spacing: 10) {
            if presentedPane == .reading {
                EditorialSourceBadge(mark: .rss, fallbackTint: .blue, size: 32, rotation: -1)
            } else {
                EditorialSymbolBadge(
                    symbol: presentedPane.symbol,
                    fallbackTint: .accentColor,
                    size: 32,
                    rotation: -1
                )
            }

            VStack(alignment: .leading, spacing: 1) {
                Text(L10n.string(presentedPane.headingKey))
                    .editorialHeading(size: 16)
                    .lineLimit(1)
                Text(L10n.string(presentedPane.subtitleKey))
                    .font(.system(size: 10))
                    .foregroundStyle(.secondary)
                    .lineLimit(1)
            }

            Spacer(minLength: 8)

            if settings.burstTestMode {
                EditorialTag(
                    text: "settings.badge.testMode".localized,
                    fallbackTint: .orange,
                    filled: settings.appTheme == .retroEditorial
                )
            } else {
                EditorialTag(
                    text: "settings.badge".localized,
                    fallbackTint: .secondary,
                    filled: settings.appTheme == .retroEditorial
                )
            }
        }
        .padding(.horizontal, 16)
        .padding(.vertical, 9)
        .editorialMasthead()
        .id(presentedPane)
        .onAppear { renderSnapshot?.recordHeader(for: presentedPane) }
        .onChange(of: presentedPane, initial: true) { _, selectedPane in
            renderSnapshot?.recordHeader(for: selectedPane)
        }
        .accessibilityElement(children: .combine)
        .accessibilityIdentifier("settings.pane.header.\(presentedPane.rawValue)")
    }
}
