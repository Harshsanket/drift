// SPDX-License-Identifier: GPL-3.0-only
import SwiftUI

struct SidebarView: View {
    @Bindable var model: ListViewModel
    let onNavigate: () -> Void

    var body: some View {
        List {
            searchSection
            statusSection
            Section("Library") {
                ForEach(TransferLibrary.shared.activeFolders) { folder in
                    Button {
                        navigate {
                            model.clearTorrentFilters()
                            model.activeFolder = folder.id
                        }
                    } label: {
                        Label { Text(folder.name).fontWeight(model.activeFolder == folder.id ? .bold : .regular) } icon: { Image(systemName: folder.filters.icon).foregroundStyle(folder.tint) }
                    }
                }
                Button { model.libraryTool = .recovery } label: { Label("Backup & Recovery", systemImage: "externaldrive.badge.timemachine") }
                if TransferLibrary.shared.foldersEnabled {
                    Button { model.libraryTool = .folders } label: { Label("Smart Folders", systemImage: "folder.badge.gearshape") }
                }
                Button { model.libraryTool = .duplicates } label: { Label("Find Duplicates", systemImage: "square.on.square") }
                Button { model.libraryTool = .history } label: { Label("History", systemImage: "clock.arrow.circlepath") }
                Button { model.libraryTool = .verify } label: { Label("Verify File", systemImage: "checkmark.shield") }
            }
            if model.showCategories { categoriesSection }
            if model.showTags { tagsSection }
            if AppSettings.shared.statsEnabled || AppSettings.shared.rssEnabled {
                toolsSection
            }
        }
        .listStyle(.sidebar)
        .onChange(of: AppSettings.shared.statsEnabled) { _, enabled in
            if !enabled, model.showStatsPane {
                model.toggleStatsPane(false)
            }
        }
        .onChange(of: AppSettings.shared.rssEnabled) { _, enabled in
            if !enabled, model.showRSSPane {
                model.toggleRSSPane(false)
            }
        }
        .scrollContentBackground(.hidden)
    }

    @ViewBuilder
    private var searchSection: some View {
        Section {
            searchRow(selected: model.showSearchPane) {
                navigate { model.toggleSearchPane(!model.showSearchPane) }
            }
            .padding(.vertical, 3)
        }
    }

    @ViewBuilder
    private var statusSection: some View {
        Section("Status") {
            ForEach(StatusFilter.sidebarCases) { filter in
                let selected = !model.showSearchPane && !model.showStatsPane && !model.showRSSPane && model.activeFolder == nil && model.statusFilter == filter
                Button {
                    navigate { model.selectStatus(filter) }
                } label: {
                    Label {
                        HStack {
                            Text(filter.label)
                            Spacer()
                            Text("\(model.count(for: filter))")
                                .foregroundStyle(.secondary)
                                .monospacedDigit()
                        }
                    } icon: {
                        Image(systemName: filter.systemImage)
                            .foregroundStyle(filter.tint)
                    }
                    .padding(.horizontal, DesignSystem.Spacing.sm)
                    .padding(.vertical, DesignSystem.Spacing.xs)
                    .frame(maxWidth: .infinity, alignment: .leading)
                    .contentShape(Rectangle())
                }
                .buttonStyle(.plain)
                .listRowBackground(selected
                    ? RoundedRectangle(cornerRadius: DesignSystem.Radius.md)
                        .fill(Color.accentColor.opacity(0.2))
                        .padding(.horizontal, DesignSystem.Spacing.sm)
                    : nil)
                .accessibilityAddTraits(selected ? .isSelected : [])
                .accessibilityIdentifier("sidebar.status.\(filter.id)")
            }
        }
    }

    @ViewBuilder
    private var categoriesSection: some View {
        Section("Categories") {
            if model.categories.isEmpty {
                Text("No categories")
                    .foregroundStyle(.tertiary)
            }
            ForEach(model.categories) { category in
                organizerRow(
                    selected: model.activeCategory == .named(category.name),
                    label: category.name
                ) {
                    navigate {
                        model.dismissSidebarPanes()
                        model.toggleCategoryFilter(.named(category.name))
                    }
                } menu: {
                    Button {
                        model.pendingText2 = category.savePath
                        model.activeDialog = .editCategory(name: category.name)
                    } label: {
                        Label("Edit…", systemImage: "pencil")
                    }
                    .disabled(!model.isConnected)
                    Button(role: .destructive) {
                        model.removeOrganizers(categoriesNames: [category.name])
                    } label: {
                        Label("Delete", systemImage: "trash")
                    }
                    .disabled(!model.isConnected)
                }
            }
            organizerRow(
                selected: model.activeCategory == .uncategorized,
                label: "Uncategorized"
            ) {
                navigate {
                    model.dismissSidebarPanes()
                    model.toggleCategoryFilter(.uncategorized)
                }
            } menu: { EmptyView() }
        }
    }

    @ViewBuilder
    private var tagsSection: some View {
        Section("Tags") {
            if model.tags.isEmpty {
                Text("No tags")
                    .foregroundStyle(.tertiary)
            }
            ForEach(model.tags, id: \.self) { tag in
                organizerRow(
                    selected: model.activeTags.contains(tag),
                    label: tag
                ) {
                    navigate {
                        model.dismissSidebarPanes()
                        model.toggleTagFilter(tag)
                    }
                } menu: {
                    Button(role: .destructive) {
                        model.removeOrganizers(tagNames: [tag])
                    } label: {
                        Label("Delete", systemImage: "trash")
                    }
                    .disabled(!model.isConnected)
                }
            }
        }
    }

    @ViewBuilder
    private var toolsSection: some View {
        Section("Tools") {
            if AppSettings.shared.statsEnabled {
                paneRow(
                    "Statistics",
                    systemImage: "chart.bar.doc.horizontal",
                    selected: model.showStatsPane,
                    help: "Transfer statistics"
                ) {
                    navigate { model.toggleStatsPane(!model.showStatsPane) }
                }
            }
            if AppSettings.shared.rssEnabled {
                paneRow(
                    "RSS Feeds",
                    systemImage: "dot.radiowaves.up.forward",
                    selected: model.showRSSPane,
                    badge: RSSManager.shared.totalUnreadCount,
                    help: "RSS feeds and automated downloader"
                ) {
                    navigate { model.toggleRSSPane(!model.showRSSPane) }
                }
            }
        }
    }

    /// The search entry is styled as a persistent, padded control rather than
    /// a bare row: unselected sidebars still show a resting background, so it
    /// reads as a search entry instead of a stray section title.
    private func searchRow(selected: Bool, action: @escaping () -> Void) -> some View {
        Button(action: action) {
            HStack(spacing: 8) {
                Image(systemName: "magnifyingglass")
                    .font(.system(size: 12, weight: .semibold))
                    .foregroundStyle(selected ? Color.accentColor : Color.secondary)
                Text("Search")
                    .foregroundStyle(selected ? Color.primary : Color.secondary)
                Spacer()
                if model.searchRunning {
                    ProgressView()
                        .controlSize(.mini)
                }
            }
            .padding(.horizontal, 10)
            .padding(.vertical, 7)
            .background {
                RoundedRectangle(cornerRadius: 7, style: .continuous)
                    .fill(selected
                          ? Color.accentColor.opacity(0.28)
                          : Color.primary.opacity(0.07))
            }
            .overlay {
                RoundedRectangle(cornerRadius: 7, style: .continuous)
                    .strokeBorder(Color.primary.opacity(selected ? 0 : 0.06), lineWidth: 1)
            }
            .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .accessibilityAddTraits(selected ? .isSelected : [])
        .accessibilityIdentifier("sidebar.search")
        .help("Search torrents")
    }

    private func paneRow(
        _ title: String,
        systemImage: String,
        selected: Bool,
        badge: Int = 0,
        help: String,
        action: @escaping () -> Void
    ) -> some View {
        Button(action: action) {
            Label {
                HStack {
                    Text(title)
                    Spacer()
                    if badge > 0 {
                        Text("\(badge)")
                            .font(.caption2.weight(.semibold).monospacedDigit())
                            .foregroundStyle(.secondary)
                    }
                }
            } icon: {
                Image(systemName: systemImage)
                    .foregroundStyle(Color.accentColor)
            }
            .padding(.horizontal, 10)
            .padding(.vertical, 4)
            .background {
                if selected {
                    RoundedRectangle(cornerRadius: 5)
                        .fill(Color.accentColor.opacity(0.28))
                }
            }
            .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .accessibilityAddTraits(selected ? .isSelected : [])
        .help(help)
    }


    private func organizerRow(
        selected: Bool,
        label: String,
        action: @escaping () -> Void,
        @ViewBuilder menu: () -> some View
    ) -> some View {
        Button(action: action) {
            HStack {
                Text(label)
                Spacer()
            }
            .padding(.horizontal, 10)
            .padding(.vertical, 4)
            .background {
                if selected {
                    RoundedRectangle(cornerRadius: 5)
                        .fill(Color.accentColor.opacity(0.28))
                }
            }
            .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .accessibilityAddTraits(selected ? .isSelected : [])
        .contextMenu { menu() }
    }

    private func navigate(_ action: () -> Void) {
        onNavigate()
        model.collapseDetailsFromOutsideClick()
        action()
    }
}
