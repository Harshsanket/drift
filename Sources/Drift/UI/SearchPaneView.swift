// SPDX-License-Identifier: GPL-3.0-only
import SwiftUI

/// Full-pane embedded indexer search (Jackett/Prowlarr).
struct SearchPaneView: View {
    @Bindable var model: ListViewModel
    let dockClearance: CGFloat
    @Environment(\.openWindow) private var openWindow


    @State private var indexers: [InstalledIndexer]?
    @State private var indexerError: String?
    @State private var showingIndexers = false
    @State private var indexerRefresh = 0

    private var indexerRequest: IndexerRequest {
        IndexerRequest(configuration: ExternalSearchSettings.shared.configuration, refresh: indexerRefresh)
    }

    private struct IndexerRequest: Equatable {
        let configuration: ExternalSearchConfiguration
        let refresh: Int
    }

    var body: some View {
        VStack(spacing: 0) {
            header
            Divider()
            searchBar
            Divider()
            content
        }
        .padding(.bottom, dockClearance)
        .task(id: indexerRequest) {
            await loadIndexers(configuration: indexerRequest.configuration)
        }
    }

    // MARK: - Header

    private var header: some View {
        HStack(spacing: 10) {
            VStack(alignment: .leading, spacing: 2) {
                Text("Search")
                    .font(.headline)
                Text(headerSubtitle)
                    .font(.caption)
                    .foregroundStyle(.secondary)
            }

            Spacer()

            if model.searchRunning {
                ProgressView()
                    .controlSize(.small)
            }

            if ExternalSearchSettings.shared.isConfigured {
                Button(indexers.map { "\($0.count) indexers" } ?? "Indexers") {
                    showingIndexers.toggle()
                }
                .popover(isPresented: $showingIndexers) { indexerPopover }
            }

            Button("Search Settings…") {
                model.searchSettingsRequest += 1
                openWindow(id: "settings")
            }
            .buttonStyle(.bordered)
            .help("Configure Jackett or Prowlarr")
        }
        .padding(.horizontal, 14)
        .padding(.vertical, 10)
    }

    private var headerSubtitle: String {
        if model.searchRunning { return "Searching configured indexers…" }
        let configuration = ExternalSearchSettings.shared.configuration
        guard configuration.isConfigured else {
            return "Connect Jackett or Prowlarr to search its indexers."
        }
        return "Searches the indexers in your configured provider."
    }

    private func loadIndexers(configuration: ExternalSearchConfiguration) async {
        indexers = nil
        indexerError = nil
        guard configuration.isConfigured else { return }
        do {
            let loaded = try await ExternalSearchClient.installedIndexers(configuration: configuration)
            guard !Task.isCancelled else { return }
            indexers = loaded
        } catch {
            guard !Task.isCancelled else { return }
            indexerError = (error as? ExternalSearchError)?.localizedDescription
                ?? (error as? TunnelProxy.RouteError)?.localizedDescription
                ?? "Couldn’t load indexers from the search provider."
        }
    }

    private var indexerPopover: some View {
        VStack(alignment: .leading, spacing: DesignSystem.Spacing.sm) {
            HStack {
                Text("Installed Indexers").font(.headline)
                Spacer()
                Button("Refresh", systemImage: "arrow.clockwise") { indexerRefresh += 1 }
                    .labelStyle(.iconOnly)
                    .help("Reload indexers from the provider")
            }
            if let indexerError {
                Text(indexerError).foregroundStyle(.secondary)
            } else if let indexers {
                if indexers.isEmpty {
                    Text("No indexers are configured in the provider.").foregroundStyle(.secondary)
                } else {
                    ScrollView {
                        VStack(alignment: .leading, spacing: DesignSystem.Spacing.sm) {
                            ForEach(indexers) { indexer in
                                HStack {
                                    Text(indexer.name)
                                    Spacer()
                                    Text(indexer.enable ? "Enabled" : "Disabled")
                                        .foregroundStyle(.secondary)
                                }
                            }
                        }
                    }
                    .frame(maxHeight: min(CGFloat(indexers.count) * 25, 280))
                }
            } else {
                ProgressView("Loading installed indexers…").controlSize(.small)
            }
        }
        .padding(DesignSystem.Spacing.lg)
        .frame(width: 320)
    }

    // MARK: - Query bar

    private var searchBar: some View {
        HStack(spacing: 8) {
            Image(systemName: "magnifyingglass")
                .foregroundStyle(.secondary)

            TextField("Search query", text: $model.searchDraft)
                .textFieldStyle(.roundedBorder)
                .onSubmit(submit)

            if model.searchRunning {
                Button("Stop") {
                    model.stopSearch()
                }
                .buttonStyle(.bordered)
            } else {
                Button("Search", action: submit)
                    .buttonStyle(.borderedProminent)
                    .disabled(!canSubmit)
            }
        }
        .padding(.horizontal, 14)
        .padding(.vertical, 10)
    }

    private var canSubmit: Bool {
        !model.searchDraft.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
            && model.isConnected && ExternalSearchSettings.shared.isConfigured && !model.searchRunning
    }

    private func submit() {
        guard canSubmit else { return }
        model.startSearch(pattern: model.searchDraft)
    }

    // MARK: - Results

    @ViewBuilder
    private var content: some View {
        if !model.searchResults.isEmpty {
            resultTable
        } else if model.searchRunning {
            VStack(spacing: DesignSystem.Spacing.md) {
                ProgressView()
                Text("Searching indexers…")
                    .foregroundStyle(.secondary)
            }
            .frame(maxWidth: .infinity, maxHeight: .infinity)
        } else if let notice = model.searchNotice {
            emptyState(icon: "magnifyingglass", text: notice)
        } else if !ExternalSearchSettings.shared.isConfigured {
            emptyState(icon: "gearshape", text: "Open Search Settings to connect a provider.")
        } else if !model.isConnected {
            emptyState(icon: "bolt.horizontal.circle", text: "Search is available when the torrent engine is connected.")
        } else {
            emptyState(icon: "magnifyingglass", text: "Enter a query to search your indexers.")
        }
    }

    private var resultTable: some View {
        Table(model.searchResults) {
            TableColumn("Name") { result in
                Text(result.fileName).lineLimit(1)
            }
            TableColumn("Indexer") { result in
                Text(result.engineName).lineLimit(1)
            }
            TableColumn("Size") { result in
                Text(result.fileSize >= 0
                     ? ByteCountFormatter.string(fromByteCount: result.fileSize, countStyle: .binary)
                     : "—")
            }
            TableColumn("Seeds") { result in
                Text(result.seeders >= 0 ? result.seeders.description : "—")
            }
            TableColumn("Leechers") { result in
                Text(result.leechers >= 0 ? result.leechers.description : "—")
            }
            TableColumn("Site") { result in
                Text(result.siteURL).lineLimit(1)
            }
            TableColumn("") { result in
                Button("Download") {
                    model.downloadSearchResult(result)
                }
                .controlSize(.small)
            }
            .width(84)
        }
        .contextMenu(forSelectionType: SearchResult.self) { selection in
            searchResultMenu(selection)
        }
        .frame(maxWidth: .infinity, maxHeight: .infinity)
    }

    @ViewBuilder
    private func searchResultMenu(_ selection: Set<SearchResult>) -> some View {
        if selection.count == 1, let result = selection.first {
            Button("Download") { model.downloadSearchResult(result) }
            Button("Copy Title") {
                NSPasteboard.general.clearContents()
                NSPasteboard.general.setString(result.fileName, forType: .string)
            }
            if let url = URL(string: result.siteURL),
               let scheme = url.scheme?.lowercased(),
               scheme == "http" || scheme == "https" {
                Button("Open Page") { NSWorkspace.shared.open(url) }
            }
        }
    }

    private func emptyState(icon: String, text: String) -> some View {
        VStack(spacing: 12) {
            Image(systemName: icon)
                .font(.system(size: 30))
                .foregroundStyle(.secondary)
            Text(text)
                .foregroundStyle(.secondary)
                .multilineTextAlignment(.center)
                .padding(.horizontal, 40)
            Spacer()
        }
        .padding(.top, 48)
        .frame(maxWidth: .infinity, maxHeight: .infinity)
    }
}
