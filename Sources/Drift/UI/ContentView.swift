// SPDX-License-Identifier: GPL-3.0-only
import SwiftUI
import AppKit

struct ContentView: View {
    @Bindable var model: ListViewModel
    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    @Environment(\.openWindow) private var openWindow
    @FocusState private var filterFocused: Bool
    @State private var detailTopInset: CGFloat = DesignSystem.Metrics.titlebarBand
    @State private var updateChecker = UpdateChecker.shared

    private var footerRadius: CGFloat {
        let collapsedRadius = DesignSystem.Metrics.statusBarHeight / 2
        return collapsedRadius - (collapsedRadius - 12) * model.detailsProgress
    }

    private var dockClearance: CGFloat {
        let reserveDetails = !model.detailsCollapsed || model.detailsProgress > 0
        let detailsHeight = reserveDetails ? DesignSystem.Metrics.detailsPanelHeight : 0
        return detailsHeight + DesignSystem.Metrics.statusBarHeight
            + DesignSystem.Metrics.statusBarBottomMargin + DesignSystem.Metrics.dockGap
    }

    /// Maps anything the OS hands us (magnet: URL callback, opening a .torrent
    /// document, dragging one in) to an add-flow source.
    static func handoff(for url: URL) -> AddSource? {
        if url.isFileURL {
            return url.pathExtension.lowercased() == "torrent" ? .torrentFile(url) : nil
        }
        if let scheme = url.scheme?.lowercased(),
           scheme == "magnet" || scheme == "http" || scheme == "https" {
            return .magnetOrURL(url.absoluteString)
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
        ZStack(alignment: .top) {
            HStack(spacing: 0) {
                SidebarView(model: model, onNavigate: { filterFocused = false })
                    .padding(.top, headerOverflow + DesignSystem.Spacing.xs)
                    .frame(width: DesignSystem.Metrics.sidebarWidth)
                    .background {
                        FrostedBackground()
                            .overlay { Color(nsColor: .windowBackgroundColor).opacity(0.18) }
                            .ignoresSafeArea(edges: .vertical)
                            .allowsHitTesting(false)
                    }

                detailPane
                    .frame(maxWidth: .infinity, maxHeight: .infinity)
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
            .onChange(of: model.selectedIDs) { _, ids in
                writeProbeLog("[model] selection count=\(ids.count) first=\(ids.first?.prefix(8) ?? "-")")
            }

            header.ignoresSafeArea(.container, edges: .top)
        }
        .navigationTitle("Drift")
        .onChange(of: reduceMotion, initial: true) { _, value in
            model.reduceDetailsMotion = value
        }
        .background(TransparentWindowAttachment())
        .background(WindowVisibilityProbe { model.setWindowVisible($0) })
        .sheet(isPresented: $model.showAddSheet) {
            AddTorrentSheet(model: model)
        }
        .sheet(isPresented: $model.showTorrentCreatorSheet) {
            TorrentCreatorSheet(model: model)
        }
        .sheet(isPresented: $model.showBoostSheet) {
            BoostSourceSheet(model: model)
        }
        .sheet(isPresented: $model.showUpdateSheet) {
            UpdatePromptSheet()
        }
        .sheet(isPresented: $updateChecker.promptVisible) {
            GitHubUpdatePrompt()
        }
        .alert("Torrent operation failed", isPresented: Binding(
            get: { model.commandError != nil },
            set: { if !$0 { model.commandError = nil } }
        )) {
            Button("OK", role: .cancel) { model.commandError = nil }
        } message: {
            Text(model.commandError ?? "")
        }
        .onOpenURL { url in
            if let handoff = Self.handoff(for: url) {
                model.handleOSHandoff(handoff)
            }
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
            writeProbeLog("[nav] content appear")
            CompletionMonitor.shared.requestPermission()
            WindowOpener.openMain = { openWindow(id: "main") }
            WindowOpener.openSettings = { openWindow(id: "settings") }
            VerificationHooks.runIfNeeded(model: model) { openWindow(id: $0) }
        }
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
                DesignSystem.Palette.windowSurface
            }
            .allowsHitTesting(false)
        }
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
        let shape = RoundedRectangle(cornerRadius: footerRadius, style: .continuous)
        let expanded = model.detailsProgress > 0
        return VStack(spacing: 0) {
            if expanded {
                DetailsPanelView(model: model)
                    .frame(height: DesignSystem.Metrics.detailsPanelHeight)
                    .frame(height: DesignSystem.Metrics.detailsPanelHeight * model.detailsProgress, alignment: .top)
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
        .background {
            if expanded {
                shape.fill(DesignSystem.Palette.windowSurface)
                    .overlay { shape.strokeBorder(.primary.opacity(0.12), lineWidth: 1) }
            }
        }
        .glassEffect(expanded ? .identity : .regular, in: shape)
        .contentShape(shape)
        .onTapGesture(count: 2) {
            writeProbeLog("[ui] footer double tap")
            model.toggleDetails()
        }
        .help(model.detailsCollapsed ? "Double-click to show details" : "Double-click to hide details")
        .padding(.horizontal, DesignSystem.Metrics.statusBarSideMargin)
        .padding(.bottom, DesignSystem.Metrics.statusBarBottomMargin)
    }
}
