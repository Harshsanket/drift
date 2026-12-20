// SPDX-License-Identifier: GPL-3.0-only
import SwiftUI
import AppKit

struct ContentView: View {
    @Bindable var model: ListViewModel
    @Environment(\.colorScheme) private var colorScheme
    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    @Environment(\.openWindow) private var openWindow
    @FocusState private var filterFocused: Bool
    @Bindable private var launchPresentation = LaunchPresentation.shared
    @Bindable private var plugins = PluginsManager.shared
    @State private var detailTopInset: CGFloat = DesignSystem.Metrics.titlebarBand

    @State private var paneHeight = DesignSystem.Metrics.detailsPanelHeight + 220

    private var panelHeight: CGFloat {
        min(DesignSystem.Metrics.detailsPanelHeight, max(200, paneHeight - 190))
    }

    private var footerRadius: CGFloat {
        let collapsedRadius = DesignSystem.Metrics.statusBarHeight / 2
        return collapsedRadius - (collapsedRadius - 12) * model.detailsProgress
    }

    private var dockClearance: CGFloat {
        let reserveDetails = model.canExpandDetails && (!model.detailsCollapsed || model.detailsProgress > 0)
        let detailsHeight = reserveDetails ? panelHeight : 0
        return detailsHeight + DesignSystem.Metrics.statusBarHeight
            + DesignSystem.Metrics.statusBarBottomMargin + DesignSystem.Metrics.dockGap
    }

    /// Maps anything the OS hands us (magnet: URL callback, opening a .torrent
    /// document, dragging one in) to an add-flow source.
    static func handoff(for url: URL) -> AddSource? {
        if url.isFileURL {
            return url.pathExtension.lowercased() == "torrent" ? .torrentFile(url) : nil
        }
        if let scheme = url.scheme?.lowercased() {
            if scheme == "magnet" || scheme == "http" || scheme == "https" {
                return .magnetOrURL(url.absoluteString)
            }

        }
        return nil
    }

    /// How far the padded header extends past whatever top safe-area inset the
    /// detail column actually has (the titlebar strip in a normal window, 0 in
    /// fullscreen). Measured, not assumed, so the header never overlaps the
    /// table's column-header row.
    private var headerOverflow: CGFloat {
        max(0, DesignSystem.Metrics.headerHeight - detailTopInset)
    }

    var body: some View {
        mainContent
            .onChange(of: reduceMotion, initial: true) { _, value in
                model.reduceDetailsMotion = value
            }
            .background(TransparentWindowAttachment())
            .background(WindowVisibilityProbe { model.setWindowVisible($0) })
            .sheet(item: $launchPresentation.sheet) { sheet in
                switch sheet {
                case .welcome: WelcomeSheet(model: model, finish: launchPresentation.finish)
                case .updated: UpdatedSheet(finish: launchPresentation.finish)
                case .bugReport: BugReportSheet()
                }
            }
            .onChange(of: launchPresentation.sheet) { old, new in
                if old == .welcome, new == nil, AppSettings.shared.completionNotifications {
                    CompletionMonitor.shared.requestPermission()
                }
            }
            .sheet(item: $model.libraryTool) { LibraryTools(model: model, tool: $0) }
            .sheet(isPresented: $model.showAddSheet, onDismiss: { MacIntegration.shared.drain() }) {
                AddTorrentSheet(model: model)
            }
            .sheet(isPresented: $model.showTorrentCreatorSheet) {
                TorrentCreatorSheet(model: model)
            }
            .sheet(isPresented: $model.showBoostSheet) {
                BoostSourceSheet(model: model)
            }
            .modifier(ContentAlertsModifier(model: model))
            .onOpenURL { url in
                if SpotlightLibrary.shared.opensPrompt(url) {
                    MacIntegration.shared.presentLinkPrompt()
                    return
                }
                if SpotlightLibrary.shared.reveal(url) { return }
                if Self.handoff(for: url) != nil { MacIntegration.shared.enqueue([url]) }
            }
            .dropDestination(for: URL.self) { urls, _ in
                for url in urls {
                    if let handoff = Self.handoff(for: url) {
                        model.handleOSHandoff(handoff)
                        return true
                    }
                }
                return false
            }
            .preferredColorScheme(AppSettings.shared.appearance.colorScheme)
            .onAppear {
                DriftTelemetry.shared.stage("window_visible")
                writeProbeLog("[nav] content appear")
                if launchPresentation.sheet != .welcome, AppSettings.shared.completionNotifications {
                    CompletionMonitor.shared.requestPermission()
                }
                WindowOpener.openDownloads = { openWindow(id: "downloads") }
                WindowOpener.openMain = { openWindow(id: "main") }
                WindowOpener.openSettings = { openWindow(id: "settings") }
                WindowOpener.openQuickAdd = { openWindow(id: "quick-add") }
                VerificationHooks.runIfNeeded(model: model) { openWindow(id: $0) }
            }
    }

    private var mainContent: some View {
        ZStack(alignment: .top) {
            HStack(spacing: 0) {
                SidebarView(model: model, onNavigate: { filterFocused = false })
                    .padding(.top, headerOverflow + DesignSystem.Spacing.xs)
                    .frame(width: DesignSystem.Metrics.sidebarWidth)
                    .background(sidebarBackground)

                detailPane
                    .frame(maxWidth: .infinity, maxHeight: .infinity)
                    .onGeometryChange(for: CGFloat.self) { $0.size.height } action: { paneHeight = $0 }
                    .onGeometryChange(for: CGRect.self) { proxy in
                        VerificationHooks.measuresFrontendLayout ? proxy.frame(in: .global) : .zero
                    } action: { frame in
                        VerificationHooks.recordFrontendFrame(frame, isDock: false)
                    }
                    .padding(.top, headerOverflow)
                    .background(DesignSystem.Palette.windowSurface)
                    .overlay(alignment: .bottom) {
                        footer
                            .onGeometryChange(for: CGRect.self) { proxy in
                                VerificationHooks.measuresFrontendLayout ? proxy.frame(in: .global) : .zero
                            } action: { frame in
                                VerificationHooks.recordFrontendFrame(frame, isDock: true)
                            }
                    }
                    .background(DetailInsetProbe { detailTopInset = $0 })
            }
            .tint(DesignSystem.Palette.accent)
            .onChange(of: model.canExpandDetails) { _, available in
                if !available { model.collapseDetailsIfOpen() }
            }
            .onChange(of: model.selectedIDs) { _, ids in
                let firstID = ids.first.map { String($0.prefix(8)) } ?? "-"
                writeProbeLog("[model] selection count=\(ids.count) first=\(firstID)")
            }

            header.ignoresSafeArea(.container, edges: .top)
        }
        .navigationTitle("Drift")
    }

    private var sidebarBackground: some View {
        FrostedBackground()
            .overlay { Color(nsColor: .windowBackgroundColor).opacity(0.18) }
            .ignoresSafeArea(edges: .vertical)
            .allowsHitTesting(false)
    }

    private var header: some View {
        GeometryReader { proxy in
            HStack(spacing: 0) {
                Spacer(minLength: DesignSystem.Metrics.controlGap)
                HeaderTrailingControls(
                    model: model,
                    availableWidth: proxy.size.width
                        - DesignSystem.Metrics.sidebarReserve,
                    filterFocused: $filterFocused
                )
            }
            .frame(height: DesignSystem.Metrics.headerHeight)
        }
        .frame(height: DesignSystem.Metrics.headerHeight)
        .background {
            HStack(spacing: 0) {
                // The sidebar’s frosted surface already extends behind this area.
                Color.clear.frame(width: DesignSystem.Metrics.sidebarWidth)
                headerSurface
            }
            .allowsHitTesting(false)
        }
    }

    private var headerSurface: Color {
        if model.showSearchPane || model.showStatsPane || model.showRSSPane {
            return DesignSystem.Palette.windowSurface
        }
        return Color(nsColor: TableZebraView.stripeColors(isDarkAppearance: colorScheme == .dark).even)
    }

    /// Reports the detail column's system top safe-area inset (titlebar band
    /// in-window, 0 fullscreen) so the padded header can overflow past it.
    private struct DetailInsetProbe: View {
        let report: (CGFloat) -> Void
        var body: some View {
            GeometryReader { proxy in
                Color.clear
                    .onAppear { report(proxy.safeAreaInsets.top) }
                    .onChange(of: proxy.safeAreaInsets.top) { _, newInset in
                        report(newInset)
                    }
            }
        }
    }

    @ViewBuilder
    private var detailPane: some View {
        if model.showSearchPane {
            SearchPaneView(model: model, dockClearance: dockClearance)
        } else if model.showStatsPane {
            StatisticsPaneView(model: model, dockClearance: dockClearance)
        } else if model.showRSSPane {
            RSSPaneView(model: model, dockClearance: dockClearance)
        } else {
            TorrentListView(model: model, dockClearance: dockClearance)
        }
    }

    private var footer: some View {
        let canExpand = model.canExpandDetails
        let expanded = canExpand && model.detailsProgress > 0
        let shape = RoundedRectangle(cornerRadius: canExpand ? footerRadius : DesignSystem.Metrics.statusBarHeight / 2,
                                     style: .continuous)
        return VStack(spacing: 0) {
            if expanded {
                DetailsPanelView(model: model)
                    .frame(height: panelHeight)
                    .frame(height: panelHeight * model.detailsProgress, alignment: .top)
                    .clipped()
                    .opacity(model.detailsProgress)
                    .allowsHitTesting(!model.detailsCollapsed)
                    .accessibilityHidden(model.detailsCollapsed)
            }

            StatusbarView(model: model)
        }
        .background {
            DockBoundsProbe { view in
                model.dockInteractionView = view
            }
        }
        .glassEffect(.regular, in: shape)
        .clipShape(shape)
        .contentShape(shape)
        .onTapGesture(count: 2) {
            guard canExpand else { return }
            writeProbeLog("[ui] footer double tap")
            model.toggleDetails()
        }
        .padding(.horizontal, DesignSystem.Metrics.statusBarSideMargin)
        .padding(.bottom, DesignSystem.Metrics.statusBarBottomMargin)
    }
}

private struct ContentAlertsModifier: ViewModifier {
    @Bindable var model: ListViewModel
    @Bindable private var plugins = PluginsManager.shared

    private var pluginUpdateMessage: String {
        let names = plugins.pluginsWithUpdates.map(\.name).joined(separator: ", ")
        return "A new version is available to sync for: \(names)."
    }

    func body(content: Content) -> some View {
        content
            .alert("Torrent operation failed", isPresented: Binding(
                get: { model.commandError != nil },
                set: { if !$0 { model.commandError = nil } }
            )) {
                Button("OK", role: .cancel) { model.commandError = nil }
            } message: {
                Text(model.commandError ?? "")
            }
            .alert("New Plugin Version Available", isPresented: $plugins.pendingUpdatePrompt) {
                Button("Sync Now") {
                    Task { await model.syncPluginUpdates() }
                }
                Button("Later", role: .cancel) {
                    plugins.dismissUpdatePrompt()
                }
            } message: {
                Text(pluginUpdateMessage)
            }
    }
}
