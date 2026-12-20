// SPDX-License-Identifier: GPL-3.0-only
import SwiftUI

struct RSSPaneView: View {
    var model: ListViewModel
    let dockClearance: CGFloat

    @Bindable private var rss = RSSManager.shared
    @State private var selectedFeedID: UUID?
    @State private var selectedArticleID: String?
    @State private var filterText = ""
    @State private var showAddFeed = false
    @State private var editingFeed: FeedSubscription?
    @State private var showRulesSheet = false

    private var selectedFeed: FeedSubscription? {
        if let id = selectedFeedID {
            return rss.feeds.first { $0.id == id }
        }
        return rss.feeds.first
    }

    private var displayedArticles: [(feed: FeedSubscription, article: FeedEntry)] {
        let query = filterText.trimmingCharacters(in: .whitespacesAndNewlines)
        let sourceFeeds: [FeedSubscription] = if let feed = selectedFeed {
            [feed]
        } else {
            rss.feeds
        }
        var items: [(FeedSubscription, FeedEntry)] = []
        for feed in sourceFeeds {
            for article in feed.articles {
                if !query.isEmpty && !article.title.localizedCaseInsensitiveContains(query) {
                    continue
                }
                items.append((feed, article))
            }
        }
        return items
    }

    private var selectedArticle: (feed: FeedSubscription, article: FeedEntry)? {
        guard let id = selectedArticleID else { return displayedArticles.first }
        return displayedArticles.first { $0.article.id == id }
    }

    var body: some View {
        VStack(spacing: 0) {
            paneHeader
            Divider().opacity(0.45)

            if rss.feeds.isEmpty {
                emptyState
            } else {
                HSplitView {
                    feedsColumn
                        .frame(minWidth: 190, idealWidth: 230, maxWidth: 300)
                    articlesColumn
                        .frame(minWidth: 360, maxWidth: .infinity)
                }
                .padding(.bottom, dockClearance)
            }
        }
        .background(DesignSystem.Palette.windowSurface)
        .sheet(isPresented: $showAddFeed) {
            FeedEditorSheet(feed: nil) { name, url, folder in
                let created = rss.addFeed(name: name, url: url, folder: folder)
                selectedFeedID = created.id
            }
        }
        .sheet(item: $editingFeed) { feed in
            FeedEditorSheet(feed: feed) { name, url, folder in
                var updated = feed
                updated.name = name
                updated.url = url
                updated.folder = folder
                rss.updateFeed(updated)
            }
        }
        .sheet(isPresented: $showRulesSheet) {
            RSSRulesSheet(model: model)
        }
    }

    private var paneHeader: some View {
        HStack(spacing: 10) {
            VStack(alignment: .leading, spacing: 2) {
                HStack(spacing: 8) {
                    Text("RSS Feeds")
                        .font(.title2.weight(.semibold))
                        .fixedSize()
                    if rss.totalUnreadCount > 0 {
                        Text("\(rss.totalUnreadCount) unread")
                            .fixedSize()
                            .font(.caption.weight(.medium).monospacedDigit())
                            .foregroundStyle(DesignSystem.Palette.accent)
                            .padding(.horizontal, 8)
                            .padding(.vertical, 2)
                            .background(Capsule().fill(DesignSystem.Palette.accent.opacity(0.14)))
                    }
                }
                let activeRules = rss.rules.filter(\.enabled).count
                Text("\(rss.feeds.count) \(rss.feeds.count == 1 ? "feed" : "feeds") · \(activeRules) active \(activeRules == 1 ? "rule" : "rules")")
                    .font(.caption)
                    .foregroundStyle(.secondary)
            }
            Spacer()

            TextField("Filter articles…", text: $filterText)
                .textFieldStyle(.roundedBorder)
                .frame(minWidth: 90, idealWidth: 150, maxWidth: 180)

            Button {
                showRulesSheet = true
            } label: {
                Label("Rules", systemImage: "slider.horizontal.3").help("Auto-download rules")
            }
            .buttonStyle(.bordered)

            Button {
                Task { await rss.refreshAllFeeds() }
            } label: {
                if rss.refreshing {
                    ProgressView().controlSize(.small)
                } else {
                    Label("Refresh All", systemImage: "arrow.clockwise")
                }
            }
            .buttonStyle(.bordered)
            .disabled(rss.refreshing || rss.feeds.isEmpty)

            Button {
                showAddFeed = true
            } label: {
                Label("New Feed", systemImage: "plus")
            }
            .buttonStyle(.borderedProminent)
        }
        .padding(.horizontal, 20)
        .padding(.vertical, 12)
    }

    private var emptyState: some View {
        VStack(spacing: 12) {
            Image(systemName: "dot.radiowaves.up.forward")
                .font(.system(size: 36))
                .foregroundStyle(.secondary)
            Text("No RSS Feeds Yet")
                .font(.headline)
            Text("Subscribe to torrent RSS or Atom feeds and configure automated download rules.")
                .font(.subheadline)
                .foregroundStyle(.secondary)
                .multilineTextAlignment(.center)
                .frame(maxWidth: 380)
            HStack(spacing: 10) {
                Button("Add RSS Feed…") { showAddFeed = true }
                    .buttonStyle(.borderedProminent)
                Button("Manage Auto-Download Rules") { showRulesSheet = true }
                    .buttonStyle(.bordered)
            }
        }
        .frame(maxWidth: .infinity, maxHeight: .infinity)
        .padding(.bottom, dockClearance)
    }

    private var feedsColumn: some View {
        List(selection: $selectedFeedID) {
            Section("Subscriptions") {
                ForEach(rss.feeds) { feed in
                    HStack(spacing: 8) {
                        Image(systemName: feed.lastError != nil ? "exclamationmark.triangle.fill" : "dot.radiowaves.left.and.right")
                            .font(.caption)
                            .foregroundStyle(feed.lastError != nil ? .orange : (feed.enabled ? DesignSystem.Palette.accent : .secondary))
                        VStack(alignment: .leading, spacing: 1) {
                            Text(feed.name)
                                .lineLimit(1)
                            if !feed.folder.isEmpty {
                                Text(feed.folder)
                                    .font(.caption2)
                                    .foregroundStyle(.secondary)
                            }
                        }
                        Spacer()
                        if feed.unreadCount > 0 {
                            Text("\(feed.unreadCount)")
                                .font(.caption2.weight(.semibold).monospacedDigit())
                                .foregroundStyle(.white)
                                .padding(.horizontal, 6)
                                .padding(.vertical, 1)
                                .background(Capsule().fill(DesignSystem.Palette.accent))
                        }
                    }
                    .tag(feed.id)
                    .contextMenu {
                        Button("Refresh Feed") {
                            Task { await rss.refreshFeed(id: feed.id) }
                        }
                        Button("Mark All as Read") {
                            rss.markFeedAllRead(feedID: feed.id)
                        }
                        Button("Edit Feed…") {
                            editingFeed = feed
                        }
                        Button(feed.enabled ? "Disable Feed" : "Enable Feed") {
                            var copy = feed
                            copy.enabled.toggle()
                            rss.updateFeed(copy)
                        }
                        Divider()
                        Button("Delete Feed", role: .destructive) {
                            if selectedFeedID == feed.id { selectedFeedID = nil }
                            rss.removeFeed(id: feed.id)
                        }
                    }
                }
            }
        }
        .listStyle(.inset)
    }

    private var articlesColumn: some View {
        VStack(spacing: 0) {
            if let feed = selectedFeed, let err = feed.lastError {
                HStack(spacing: 8) {
                    Image(systemName: "exclamationmark.triangle.fill")
                        .foregroundStyle(.orange)
                    Text("Feed error: \(err)")
                        .font(.caption)
                        .foregroundStyle(.secondary)
                    Spacer()
                    Button("Retry") { Task { await rss.refreshFeed(id: feed.id) } }
                        .buttonStyle(.bordered)
                        .controlSize(.small)
                }
                .padding(.horizontal, 14)
                .padding(.vertical, 6)
                .background(Color.orange.opacity(0.08))
            }

            List(displayedArticles, id: \.article.id, selection: $selectedArticleID) { pair in
                HStack(spacing: 10) {
                    Circle()
                        .fill(pair.article.isRead ? Color.clear : DesignSystem.Palette.accent)
                        .frame(width: 7, height: 7)

                    VStack(alignment: .leading, spacing: 2) {
                        Text(pair.article.title)
                            .font(.callout.weight(pair.article.isRead ? .regular : .semibold))
                            .lineLimit(1)
                        HStack(spacing: 8) {
                            if let date = pair.article.publishedAt {
                                Text(date.formatted(.dateTime.month(.abbreviated).day().hour().minute()))
                            }
                            if let size = pair.article.sizeBytes, size > 0 {
                                Text(DesignSystem.Format.size(size))
                            }
                            if rss.isImporting(pair.article.id) {
                                Text("Adding…")
                            } else if rss.failedImports.contains(pair.article.id) {
                                Text("Couldn’t add torrent").foregroundStyle(.orange)
                            } else if rss.downloadedArticleIDs.contains(pair.article.id) {
                                Text("Added to Drift")
                                    .foregroundStyle(DesignSystem.Palette.connectionOK)
                            }
                        }
                        .font(.caption2)
                        .foregroundStyle(.secondary)
                    }
                    Spacer()
                    Button(rss.failedImports.contains(pair.article.id) ? "Retry" : "Download") {
                        rss.downloadArticle(pair.article, feedID: pair.feed.id)
                    }
                    .buttonStyle(.bordered)
                    .controlSize(.small)
                    .disabled(pair.article.torrentURL.isEmpty || !model.isConnected || rss.isImporting(pair.article.id))
                }
                .padding(.vertical, 2)
                .contextMenu {
                    Button("Download Torrent") {
                        rss.downloadArticle(pair.article, feedID: pair.feed.id)
                    }
                    .disabled(pair.article.torrentURL.isEmpty || !model.isConnected || rss.isImporting(pair.article.id))

                    Button("Add with Options…") {
                        rss.markArticleRead(feedID: pair.feed.id, articleID: pair.article.id, read: true)
                        model.handleOSHandoff(.magnetOrURL(pair.article.torrentURL))
                    }
                    .disabled(pair.article.torrentURL.isEmpty)

                    Button(pair.article.isRead ? "Mark Unread" : "Mark Read") {
                        rss.markArticleRead(feedID: pair.feed.id, articleID: pair.article.id, read: !pair.article.isRead)
                    }
                    if let url = URL(string: pair.article.link) {
                        Button("Open Article in Browser") {
                            NSWorkspace.shared.open(url)
                        }
                    }
                }
            }
            .listStyle(.inset)

            if let current = selectedArticle {
                Divider().opacity(0.45)
                VStack(alignment: .leading, spacing: 6) {
                    HStack {
                        Text(current.article.title)
                            .font(.subheadline.weight(.semibold))
                            .lineLimit(1)
                        Spacer()
                        Button(rss.failedImports.contains(current.article.id) ? "Retry" : "Download") {
                            rss.downloadArticle(current.article, feedID: current.feed.id)
                        }
                        .buttonStyle(.borderedProminent)
                        .controlSize(.small)
                        .disabled(current.article.torrentURL.isEmpty || !model.isConnected || rss.isImporting(current.article.id))
                    }
                    if !current.article.summary.isEmpty {
                        Text(current.article.summary)
                            .font(.caption)
                            .foregroundStyle(.secondary)
                            .lineLimit(3)
                    }
                }
                .padding(12)
                .background(.quaternary.opacity(0.25))
            }
        }
    }
}

private struct FeedEditorSheet: View {
    let feed: FeedSubscription?
    let onSave: (String, String, String) -> Void
    @Environment(\.dismiss) private var dismiss

    @State private var name = ""
    @State private var url = ""
    @State private var folder = ""

    var body: some View {
        VStack(alignment: .leading, spacing: 12) {
            Text(feed == nil ? "New RSS Feed" : "Edit RSS Feed")
                .font(.headline)

            Form {
                TextField("Feed URL", text: $url, prompt: Text("https://example.com/rss.xml"))
                TextField("Name (optional)", text: $name, prompt: Text("Auto-detected from feed"))
                TextField("Folder (optional)", text: $folder, prompt: Text("e.g. Linux ISOs"))
            }
            .formStyle(.grouped)

            HStack {
                Spacer()
                Button("Cancel") { dismiss() }
                    .keyboardShortcut(.cancelAction)
                Button(feed == nil ? "Subscribe" : "Save") {
                    onSave(name, url, folder)
                    dismiss()
                }
                .buttonStyle(.borderedProminent)
                .keyboardShortcut(.defaultAction)
                .disabled(url.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty)
            }
        }
        .padding(18)
        .frame(width: 440)
        .onAppear {
            if let feed {
                name = feed.name
                url = feed.url
                folder = feed.folder
            }
        }
    }
}

struct RSSRulesSheet: View {
    var model: ListViewModel
    @Bindable private var rss = RSSManager.shared
    @Environment(\.dismiss) private var dismiss

    @State private var selectedRuleID: UUID?
    @State private var draft = RSSAutoRule(name: "New Rule")

    var body: some View {
        VStack(spacing: 0) {
            HStack {
                Text("RSS Auto-Download Rules")
                    .font(.headline)
                Spacer()
                Button {
                    let rule = RSSAutoRule(name: "Rule \(rss.rules.count + 1)")
                    rss.addRule(rule)
                    selectedRuleID = rule.id
                    draft = rule
                } label: {
                    Label("New Rule", systemImage: "plus")
                }
                .buttonStyle(.bordered)
                Button("Done") { dismiss() }
                    .buttonStyle(.borderedProminent)
            }
            .padding(14)

            Divider()

            HSplitView {
                List(rss.rules, selection: $selectedRuleID) { rule in
                    HStack {
                        Toggle("", isOn: Binding(
                            get: { rule.enabled },
                            set: { enabled in
                                var copy = rule
                                copy.enabled = enabled
                                rss.updateRule(copy)
                                if selectedRuleID == rule.id { draft.enabled = enabled }
                            }
                        ))
                        .labelsHidden()
                        Text(rule.name)
                            .lineLimit(1)
                        Spacer()
                    }
                    .tag(rule.id)
                    .contextMenu {
                        Button("Delete Rule", role: .destructive) {
                            rss.removeRule(id: rule.id)
                            if selectedRuleID == rule.id {
                                selectedRuleID = rss.rules.first?.id
                            }
                        }
                    }
                }
                .frame(minWidth: 180, idealWidth: 210)
                .onChange(of: selectedRuleID) { _, id in
                    if let id, let rule = rss.rules.first(where: { $0.id == id }) {
                        draft = rule
                    }
                }

                if selectedRuleID != nil {
                    Form {
                        Section("Rule Definition") {
                            TextField("Rule name", text: $draft.name)
                            Toggle("Enabled", isOn: $draft.enabled)
                            Toggle("Use Regular Expressions", isOn: $draft.useRegex)
                            TextField("Must contain", text: $draft.mustContain, prompt: Text("e.g. *Ubuntu*24.04*"))
                            TextField("Must not contain", text: $draft.mustNotContain, prompt: Text("e.g. *beta*|*alpha*"))
                            TextField("Episode filter", text: $draft.episodeFilter, prompt: Text("e.g. 1x01-10;2x01-"))
                            Toggle("Smart episode filter (skip duplicate episodes)", isOn: $draft.smartFilter)
                            Stepper("Ignore subsequent matches for \(draft.ignoreDays) day(s)", value: $draft.ignoreDays, in: 0...365)
                        }

                        Section("Apply to Feeds") {
                            if rss.feeds.isEmpty {
                                Text("No feeds subscribed.")
                                    .foregroundStyle(.secondary)
                            } else {
                                Text("Leave all unchecked to match every feed.")
                                    .font(.caption)
                                    .foregroundStyle(.secondary)
                                ForEach(rss.feeds) { feed in
                                    Toggle(feed.name, isOn: Binding(
                                        get: { draft.affectedFeedIDs.contains(feed.id) },
                                        set: { included in
                                            if included {
                                                if !draft.affectedFeedIDs.contains(feed.id) {
                                                    draft.affectedFeedIDs.append(feed.id)
                                                }
                                            } else {
                                                draft.affectedFeedIDs.removeAll { $0 == feed.id }
                                            }
                                        }
                                    ))
                                }
                            }
                        }

                        Section("Torrent Options") {
                            Picker("Category", selection: $draft.assignedCategory) {
                                Text("None").tag("")
                                ForEach(model.categories) { cat in
                                    Text(cat.name).tag(cat.name)
                                }
                            }
                            TextField("Save path override (optional)", text: $draft.savePath)
                            Picker("Content layout", selection: $draft.contentLayout) {
                                ForEach(ContentLayout.allCases, id: \.rawValue) { layout in
                                    Text(layout.rawValue).tag(layout.rawValue)
                                }
                            }
                            Toggle("Add stopped", isOn: $draft.addStopped)
                            Toggle("Sequential download", isOn: $draft.sequential)
                        }

                        let matches = rss.matchingArticles(for: draft)
                        Section("Matching Articles (\(matches.count))") {
                            if matches.isEmpty {
                                Text("No current feed articles match this rule.")
                                    .font(.caption)
                                    .foregroundStyle(.secondary)
                            } else {
                                ForEach(matches.prefix(8), id: \.article.id) { match in
                                    Text(match.article.title)
                                        .font(.caption)
                                        .lineLimit(1)
                                }
                            }
                        }

                        Section {
                            HStack {
                                Button("Delete Rule", role: .destructive) {
                                    let id = draft.id
                                    rss.removeRule(id: id)
                                    selectedRuleID = rss.rules.first?.id
                                }
                                Spacer()
                                Button("Save Rule") {
                                    rss.updateRule(draft)
                                }
                                .buttonStyle(.borderedProminent)
                            }
                        }
                    }
                    .formStyle(.grouped)
                } else {
                    VStack(spacing: 8) {
                        Text("Select or create a rule")
                            .foregroundStyle(.secondary)
                    }
                    .frame(maxWidth: .infinity, maxHeight: .infinity)
                }
            }
        }
        .frame(width: 760, height: 540)
        .onAppear {
            if selectedRuleID == nil, let first = rss.rules.first {
                selectedRuleID = first.id
                draft = first
            }
        }
    }
}
