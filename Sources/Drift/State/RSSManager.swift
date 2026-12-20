// SPDX-License-Identifier: GPL-3.0-only
import Foundation
import Observation

struct FeedEntry: Identifiable, Codable, Equatable, Sendable {
    var id: String
    var title: String
    var link: String
    var torrentURL: String
    var publishedAt: Date?
    var sizeBytes: Int64?
    var summary: String
    var isRead: Bool = false
}

struct FeedSubscription: Identifiable, Codable, Equatable, Sendable {
    var id: UUID = UUID()
    var name: String
    var url: String
    var folder: String = ""
    var enabled: Bool = true
    var lastUpdated: Date?
    var lastError: String?
    var articles: [FeedEntry] = []

    var unreadCount: Int {
        articles.count { !$0.isRead }
    }
}

struct RSSAutoRule: Identifiable, Codable, Equatable, Sendable {
    var id: UUID = UUID()
    var name: String
    var enabled: Bool = true
    var mustContain: String = ""
    var mustNotContain: String = ""
    var useRegex: Bool = false
    var episodeFilter: String = ""
    var smartFilter: Bool = false
    var ignoreDays: Int = 0
    var affectedFeedIDs: [UUID] = []
    var assignedCategory: String = ""
    var assignedTags: [String] = []
    var savePath: String = ""
    var contentLayout: String = "Original"
    var addStopped: Bool = false
    var sequential: Bool = false
    var lastMatchedAt: Date?
    var matchedEpisodes: [String] = []
}

struct RSSCookie: Identifiable, Codable, Equatable, Sendable {
    var id: UUID = UUID()
    var domain: String
    var cookieHeader: String
}

// MARK: - XML Feed Parser (RSS 2.0 & Atom)

enum FeedXMLParser {
    static func parse(data: Data, feedTitleFallback: String = "Feed") throws -> (title: String, articles: [FeedEntry]) {
        let delegate = ParserDelegate(fallbackTitle: feedTitleFallback)
        let parser = XMLParser(data: data)
        parser.delegate = delegate
        parser.shouldProcessNamespaces = false
        guard parser.parse() else {
            throw parser.parserError ?? NSError(domain: "Drift.RSS", code: 1, userInfo: [
                NSLocalizedDescriptionKey: "Invalid RSS or Atom XML feed"
            ])
        }
        return (delegate.feedTitle, delegate.articles)
    }

    private final class ParserDelegate: NSObject, XMLParserDelegate {
        var feedTitle: String
        var articles: [FeedEntry] = []

        private var inChannel = false
        private var inEntry = false
        private var currentElement = ""
        private var textBuffer = ""

        private var itemTitle = ""
        private var itemLink = ""
        private var itemTorrentURL = ""
        private var itemGUID = ""
        private var itemDate = ""
        private var itemSummary = ""
        private var itemSize: Int64?
        private var channelTitleCaptured = false

        init(fallbackTitle: String) {
            self.feedTitle = fallbackTitle
        }

        func parser(
            _ parser: XMLParser,
            didStartElement elementName: String,
            namespaceURI: String?,
            qualifiedName qName: String?,
            attributes attributeDict: [String: String]
        ) {
            let local = elementName.components(separatedBy: ":").last?.lowercased() ?? elementName.lowercased()
            currentElement = local
            textBuffer = ""

            if local == "channel" || local == "feed" {
                inChannel = true
            } else if local == "item" || local == "entry" {
                inEntry = true
                itemTitle = ""
                itemLink = ""
                itemTorrentURL = ""
                itemGUID = ""
                itemDate = ""
                itemSummary = ""
                itemSize = nil
            } else if inEntry, local == "enclosure" {
                if let url = attributeDict["url"], !url.isEmpty {
                    let type = attributeDict["type"]?.lowercased() ?? ""
                    if itemTorrentURL.isEmpty || type.contains("bittorrent") || url.hasPrefix("magnet:") || url.lowercased().hasSuffix(".torrent") {
                        itemTorrentURL = url
                    }
                }
                if let lengthStr = attributeDict["length"], let bytes = Int64(lengthStr), bytes > 0 {
                    itemSize = bytes
                }
            } else if inEntry, local == "link", let href = attributeDict["href"], !href.isEmpty {
                let rel = attributeDict["rel"]?.lowercased() ?? "alternate"
                let type = attributeDict["type"]?.lowercased() ?? ""
                if rel == "enclosure" || type.contains("bittorrent") || href.hasPrefix("magnet:") || href.lowercased().hasSuffix(".torrent") {
                    itemTorrentURL = href
                } else if itemLink.isEmpty {
                    itemLink = href
                }
                if let lenStr = attributeDict["length"], let bytes = Int64(lenStr), bytes > 0 {
                    itemSize = bytes
                }
            }
        }

        func parser(_ parser: XMLParser, foundCharacters string: String) {
            textBuffer += string
        }

        func parser(_ parser: XMLParser, foundCDATA CDATABlock: Data) {
            if let str = String(data: CDATABlock, encoding: .utf8) {
                textBuffer += str
            }
        }

        func parser(
            _ parser: XMLParser,
            didEndElement elementName: String,
            namespaceURI: String?,
            qualifiedName qName: String?
        ) {
            let local = elementName.components(separatedBy: ":").last?.lowercased() ?? elementName.lowercased()
            let full = elementName.lowercased()
            let trimmed = textBuffer.trimmingCharacters(in: .whitespacesAndNewlines)

            if inEntry {
                switch local {
                case "title":
                    if itemTitle.isEmpty { itemTitle = trimmed }
                case "link":
                    if itemLink.isEmpty && !trimmed.isEmpty { itemLink = trimmed }
                case "guid", "id":
                    if itemGUID.isEmpty { itemGUID = trimmed }
                case "pubdate", "published", "updated":
                    if itemDate.isEmpty { itemDate = trimmed }
                case "description", "summary", "content":
                    if itemSummary.isEmpty { itemSummary = trimmed }
                case "magneturi":
                    if itemTorrentURL.isEmpty && trimmed.hasPrefix("magnet:") {
                        itemTorrentURL = trimmed
                    }
                case "contentlength":
                    if itemSize == nil, let bytes = Int64(trimmed), bytes > 0 {
                        itemSize = bytes
                    }
                default:
                    if full == "torrent:magneturi", itemTorrentURL.isEmpty, trimmed.hasPrefix("magnet:") {
                        itemTorrentURL = trimmed
                    }
                }

                if local == "item" || local == "entry" {
                    if itemTorrentURL.isEmpty {
                        if itemLink.hasPrefix("magnet:") || itemLink.lowercased().contains(".torrent") {
                            itemTorrentURL = itemLink
                        } else if let magnet = extractMagnet(from: itemSummary) {
                            itemTorrentURL = magnet
                        } else {
                            itemTorrentURL = itemLink
                        }
                    }
                    let id = !itemGUID.isEmpty ? itemGUID : (!itemLink.isEmpty ? itemLink : itemTitle)
                    if !id.isEmpty && !itemTitle.isEmpty {
                        articles.append(FeedEntry(
                            id: id,
                            title: itemTitle,
                            link: itemLink,
                            torrentURL: itemTorrentURL,
                            publishedAt: parseDate(itemDate),
                            sizeBytes: itemSize,
                            summary: stripHTML(itemSummary)
                        ))
                    }
                    inEntry = false
                }
            } else if inChannel, local == "title", !channelTitleCaptured, !trimmed.isEmpty {
                feedTitle = trimmed
                channelTitleCaptured = true
            }
            textBuffer = ""
            currentElement = ""
        }

        private func extractMagnet(from text: String) -> String? {
            guard let range = text.range(of: "magnet:?xt=", options: .caseInsensitive) else { return nil }
            let suffix = text[range.lowerBound...]
            let end = suffix.firstIndex(where: { $0.isWhitespace || $0 == "\"" || $0 == "'" || $0 == "<" }) ?? suffix.endIndex
            return String(suffix[..<end])
        }

        private func stripHTML(_ html: String) -> String {
            html.replacingOccurrences(of: "<[^>]+>", with: " ", options: .regularExpression)
                .replacingOccurrences(of: "\\s+", with: " ", options: .regularExpression)
                .trimmingCharacters(in: .whitespacesAndNewlines)
        }

        private func parseDate(_ raw: String) -> Date? {
            guard !raw.isEmpty else { return nil }
            let iso = ISO8601DateFormatter()
            iso.formatOptions = [.withInternetDateTime, .withFractionalSeconds]
            if let d = iso.date(from: raw) { return d }
            iso.formatOptions = [.withInternetDateTime]
            if let d = iso.date(from: raw) { return d }

            for format in [
                "EEE, dd MMM yyyy HH:mm:ss Z",
                "EEE, dd MMM yyyy HH:mm:ss zzz",
                "dd MMM yyyy HH:mm:ss Z",
                "yyyy-MM-dd HH:mm:ss"
            ] {
                let df = DateFormatter()
                df.locale = Locale(identifier: "en_US_POSIX")
                df.dateFormat = format
                if let d = df.date(from: raw) { return d }
            }
            return nil
        }
    }
}

// MARK: - Rule Matching

enum RSSRuleMatcher {
    static func matches(rule: RSSAutoRule, article: FeedEntry, now: Date = Date()) -> Bool {
        guard rule.enabled else { return false }
        if rule.ignoreDays > 0, let last = rule.lastMatchedAt {
            let cooldown = TimeInterval(rule.ignoreDays) * 86_400
            if now.timeIntervalSince(last) < cooldown {
                return false
            }
        }

        let title = article.title
        if !rule.mustContain.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
            guard matchesPattern(rule.mustContain, text: title, useRegex: rule.useRegex) else {
                return false
            }
        }
        if !rule.mustNotContain.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
            if matchesPattern(rule.mustNotContain, text: title, useRegex: rule.useRegex) {
                return false
            }
        }
        if !rule.episodeFilter.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
            guard let ep = extractEpisode(from: title),
                  matchesEpisodeFilter(rule.episodeFilter, episode: ep) else {
                return false
            }
        }
        if rule.smartFilter, let ep = extractEpisode(from: title) {
            let key = String(format: "S%02dE%02d", ep.season, ep.episode)
            if rule.matchedEpisodes.contains(key) {
                return false
            }
        }
        return !article.torrentURL.isEmpty
    }

    static func matchesPattern(_ pattern: String, text: String, useRegex: Bool) -> Bool {
        if useRegex {
            return (try? NSRegularExpression(pattern: pattern, options: [.caseInsensitive]))?
                .firstMatch(in: text, range: NSRange(text.startIndex..., in: text)) != nil
        }
        // Wildcard tokens separated by | (or whitespace-free OR): e.g. "*1080p*|*720p*"
        let tokens = pattern.split(separator: "|").map { $0.trimmingCharacters(in: .whitespaces) }.filter { !$0.isEmpty }
        let candidates = tokens.isEmpty ? [pattern] : tokens
        for token in candidates {
            let escaped = NSRegularExpression.escapedPattern(for: token)
                .replacingOccurrences(of: "\\*", with: ".*")
                .replacingOccurrences(of: "\\?", with: ".")
            let regexPattern = token.contains("*") || token.contains("?") ? "^\(escaped)$" : escaped
            if let regex = try? NSRegularExpression(pattern: regexPattern, options: [.caseInsensitive]),
               regex.firstMatch(in: text, range: NSRange(text.startIndex..., in: text)) != nil {
                return true
            }
        }
        return false
    }

    static func extractEpisode(from title: String) -> (season: Int, episode: Int)? {
        let patterns = [
            #"(?i)S(\d{1,2})\s*E(\d{1,3})"#,
            #"(?i)\b(\d{1,2})x(\d{1,3})\b"#,
            #"(?i)\bE(\d{1,3})\b"#
        ]
        for (idx, pattern) in patterns.enumerated() {
            guard let regex = try? NSRegularExpression(pattern: pattern),
                  let match = regex.firstMatch(in: title, range: NSRange(title.startIndex..., in: title)) else {
                continue
            }
            if idx == 2, let r = Range(match.range(at: 1), in: title), let ep = Int(title[r]) {
                return (1, ep)
            }
            if let r1 = Range(match.range(at: 1), in: title),
               let r2 = Range(match.range(at: 2), in: title),
               let season = Int(title[r1]),
               let ep = Int(title[r2]) {
                return (season, ep)
            }
        }
        return nil
    }

    static func matchesEpisodeFilter(_ filter: String, episode: (season: Int, episode: Int)) -> Bool {
        // Supports qBittorrent syntax like "1x01-10;1x15-;2x01" or "S01E01-E10"
        let parts = filter
            .replacingOccurrences(of: ",", with: ";")
            .split(separator: ";")
            .map { $0.trimmingCharacters(in: .whitespaces) }
            .filter { !$0.isEmpty }
        for part in parts {
            let normalized = part
                .replacingOccurrences(of: "S", with: "", options: .caseInsensitive)
                .replacingOccurrences(of: "E", with: "x", options: .caseInsensitive)
            let sx = normalized.split(separator: "x", maxSplits: 1).map(String.init)
            guard sx.count == 2, let season = Int(sx[0]), season == episode.season else { continue }
            let epPart = sx[1]
            if epPart.contains("-") {
                let bounds = epPart.split(separator: "-", omittingEmptySubsequences: false).map(String.init)
                if bounds.count == 2 {
                    let lo = Int(bounds[0]) ?? 0
                    let hi = bounds[1].isEmpty ? Int.max : (Int(bounds[1]) ?? Int.max)
                    if episode.episode >= lo && episode.episode <= hi { return true }
                }
            } else if let exact = Int(epPart), exact == episode.episode {
                return true
            }
        }
        return false
    }
}

// MARK: - RSS Manager

@MainActor
@Observable
final class RSSManager {
    static let shared = RSSManager()

    private struct PersistedState: Codable {
        var feeds: [FeedSubscription] = []
        var rules: [RSSAutoRule] = []
        var cookies: [RSSCookie] = []
        var downloadedArticleIDs: Set<String> = []
    }

    private let defaults: UserDefaults
    private let stateURL: URL
    private let session: URLSession

    var feeds: [FeedSubscription] = []
    var rules: [RSSAutoRule] = []
    var cookies: [RSSCookie] = []
    private(set) var downloadedArticleIDs: Set<String> = []

    var fetchingEnabled: Bool {
        didSet {
            defaults.set(fetchingEnabled, forKey: "drift.rss.fetchingEnabled")
            rescheduleTimer()
        }
    }
    var autoDownloadingEnabled: Bool {
        didSet { defaults.set(autoDownloadingEnabled, forKey: "drift.rss.autoDownloadEnabled") }
    }
    var refreshIntervalMinutes: Int {
        didSet {
            let clamped = max(1, refreshIntervalMinutes)
            if clamped != refreshIntervalMinutes { refreshIntervalMinutes = clamped }
            defaults.set(refreshIntervalMinutes, forKey: "drift.rss.refreshMinutes")
            rescheduleTimer()
        }
    }
    var maxArticlesPerFeed: Int {
        didSet {
            let clamped = max(10, min(500, maxArticlesPerFeed))
            if clamped != maxArticlesPerFeed { maxArticlesPerFeed = clamped }
            defaults.set(maxArticlesPerFeed, forKey: "drift.rss.maxArticles")
        }
    }

    private(set) var refreshing = false
    private var timerTask: Task<Void, Never>?
    private var downloadHandler: AutomaticImport?
    private(set) var failedImports = Set<String>()
    func isImporting(_ id: String) -> Bool { pending[id] != nil }
    private var pending: [String: (ruleID: UUID?, episode: String?)] = [:]

    var totalUnreadCount: Int {
        feeds.reduce(0) { $0 + $1.unreadCount }
    }

    init(defaults: UserDefaults = .standard, stateURL: URL? = nil, session: URLSession = .shared) {
        self.defaults = defaults
        self.session = session
        if let stateURL {
            self.stateURL = stateURL
        } else {
            let support = FileManager.default.urls(for: .applicationSupportDirectory, in: .userDomainMask).first
                ?? FileManager.default.temporaryDirectory
            self.stateURL = support.appendingPathComponent("Drift/rss-state.json")
        }

        self.fetchingEnabled = defaults.object(forKey: "drift.rss.fetchingEnabled") as? Bool ?? true
        self.autoDownloadingEnabled = defaults.object(forKey: "drift.rss.autoDownloadEnabled") as? Bool ?? true
        self.refreshIntervalMinutes = max(1, defaults.object(forKey: "drift.rss.refreshMinutes") as? Int ?? 30)
        self.maxArticlesPerFeed = max(10, defaults.object(forKey: "drift.rss.maxArticles") as? Int ?? 100)

        loadState()
    }

    func start(downloadHandler: @escaping AutomaticImport) {
        self.downloadHandler = downloadHandler
        rescheduleTimer()
    }

    func stop() {
        downloadHandler = nil
        timerTask?.cancel()
        timerTask = nil
    }

    // MARK: Feeds

    @discardableResult
    func addFeed(name: String, url: String, folder: String = "") -> FeedSubscription {
        let trimmedURL = url.trimmingCharacters(in: .whitespacesAndNewlines)
        let trimmedName = name.trimmingCharacters(in: .whitespacesAndNewlines)
        let placeholder = URL(string: trimmedURL)?.host ?? "Feed Subscription"
        let feed = FeedSubscription(
            name: trimmedName.isEmpty ? placeholder : trimmedName,
            url: trimmedURL,
            folder: folder.trimmingCharacters(in: .whitespacesAndNewlines)
        )
        feeds.append(feed)
        saveState()
        Task { await refreshFeed(id: feed.id) }
        return feed
    }

    func updateFeed(_ feed: FeedSubscription) {
        guard let idx = feeds.firstIndex(where: { $0.id == feed.id }) else { return }
        feeds[idx] = feed
        saveState()
    }

    func removeFeed(id: UUID) {
        feeds.removeAll { $0.id == id }
        failedImports.formIntersection(feeds.flatMap { $0.articles.map(\.id) })
        for idx in rules.indices {
            guard rules[idx].affectedFeedIDs.contains(id) else { continue }
            rules[idx].affectedFeedIDs.removeAll { $0 == id }
            // An empty selection means every feed. Never broaden a scoped rule on removal.
            if rules[idx].affectedFeedIDs.isEmpty { rules[idx].enabled = false }
        }
        saveState()
    }

    func markArticleRead(feedID: UUID, articleID: String, read: Bool = true) {
        guard let fIdx = feeds.firstIndex(where: { $0.id == feedID }),
              let aIdx = feeds[fIdx].articles.firstIndex(where: { $0.id == articleID }) else { return }
        feeds[fIdx].articles[aIdx].isRead = read
        saveState()
    }

    func markFeedAllRead(feedID: UUID) {
        guard let fIdx = feeds.firstIndex(where: { $0.id == feedID }) else { return }
        for aIdx in feeds[fIdx].articles.indices {
            feeds[fIdx].articles[aIdx].isRead = true
        }
        saveState()
    }

    func refreshAllFeeds() async {
        guard !refreshing else { return }
        refreshing = true
        defer { refreshing = false }
        for feed in feeds where feed.enabled {
            await refreshFeed(id: feed.id)
        }
    }

    func refreshFeed(id: UUID) async {
        guard let idx = feeds.firstIndex(where: { $0.id == id }) else { return }
        let feed = feeds[idx]
        guard let url = URL(string: feed.url) else {
            feeds[idx].lastError = "Invalid feed URL"
            saveState()
            DriftTelemetry.shared.diagnostic("rss_invalid_url")
            return
        }

        var request = URLRequest(url: url, timeoutInterval: 20)
        request.setValue("Drift/2.2 RSS", forHTTPHeaderField: "User-Agent")
        if let host = url.host?.lowercased(),
           let cookie = cookies.first(where: { host == $0.domain.lowercased() || host.hasSuffix("." + $0.domain.lowercased()) }) {
            request.setValue(cookie.cookieHeader, forHTTPHeaderField: "Cookie")
        }

        do {
            let (data, response) = try await session.data(for: request)
            if let http = response as? HTTPURLResponse, http.statusCode >= 400 {
                throw NSError(domain: "Drift.RSS", code: http.statusCode, userInfo: [
                    NSLocalizedDescriptionKey: "HTTP \(http.statusCode)"
                ])
            }
            let parsed = try FeedXMLParser.parse(data: data, feedTitleFallback: feed.name)
            guard let currentIdx = feeds.firstIndex(where: { $0.id == id && $0.url == feed.url }) else { return }

            let readSet = Set(feeds[currentIdx].articles.filter(\.isRead).map(\.id))
            var merged = Array(parsed.articles.prefix(maxArticlesPerFeed)).map { art -> FeedEntry in
                var copy = art
                if readSet.contains(art.id) { copy.isRead = true }
                return copy
            }
            if feeds[currentIdx].name.isEmpty
                || feeds[currentIdx].name == url.host
                || feeds[currentIdx].name == "Feed Subscription" {
                feeds[currentIdx].name = parsed.title
            }
            feeds[currentIdx].articles = merged
            if !failedImports.isEmpty { failedImports.formIntersection(feeds.flatMap { $0.articles.map(\.id) }) }
            feeds[currentIdx].lastUpdated = Date()
            feeds[currentIdx].lastError = nil
            saveState()

            if autoDownloadingEnabled {
                evaluateRules(for: feeds[currentIdx])
            }
            merged.removeAll()
        } catch {
            let nsError = error as NSError
            let metricKey = nsError.domain == "Drift.RSS" ? "http_status" : "error_code"
            DriftTelemetry.shared.diagnostic("rss_fetch_failed", metrics: [metricKey: Double(nsError.code)])
            if let currentIdx = feeds.firstIndex(where: { $0.id == id && $0.url == feed.url }) {
                feeds[currentIdx].lastError = error.localizedDescription
                saveState()
            }
        }
    }

    func downloadArticle(_ article: FeedEntry, feedID: UUID, options: AddOptions? = nil) {
        guard !article.torrentURL.isEmpty else { return }
        let resolved = options ?? AddOptions(savePath: AppSettings.shared.defaultSavePath)
        submit(article, feedID: feedID, options: resolved, rule: nil)
    }

    private func submit(_ article: FeedEntry, feedID: UUID, options: AddOptions, rule: RSSAutoRule?) {
        guard let downloadHandler, pending[article.id] == nil else { return }
        let episode = rule?.smartFilter == true ? RSSRuleMatcher.extractEpisode(from: article.title).map {
            String(format: "S%02dE%02d", $0.season, $0.episode)
        } : nil
        if let rule, pending.values.contains(where: {
            $0.ruleID == rule.id && (rule.ignoreDays > 0 || (episode != nil && $0.episode == episode))
        }) { return }
        failedImports.remove(article.id)
        pending[article.id] = (rule?.id, episode)
        downloadHandler(.magnetOrURL(article.torrentURL), options) { [weak self] accepted in
            guard let self else { return }
            self.pending[article.id] = nil
            guard accepted else {
                if self.feeds.contains(where: { $0.id == feedID && $0.articles.contains { $0.id == article.id } }) {
                    self.failedImports.insert(article.id)
                }
                return
            }
            self.downloadedArticleIDs.insert(article.id)
            if let rule, let index = self.rules.firstIndex(where: { $0.id == rule.id }) {
                self.rules[index].lastMatchedAt = Date()
                if let episode, !self.rules[index].matchedEpisodes.contains(episode) {
                    self.rules[index].matchedEpisodes.append(episode)
                }
            }
            if let i = self.feeds.firstIndex(where: { $0.id == feedID }),
               let j = self.feeds[i].articles.firstIndex(where: { $0.id == article.id }) {
                self.feeds[i].articles[j].isRead = true
            }
            self.saveState()
        }
    }

    // MARK: Rules & Cookies

    func addRule(_ rule: RSSAutoRule) {
        rules.append(rule)
        saveState()
        if autoDownloadingEnabled {
            for feed in feeds where feed.enabled {
                evaluateRules(for: feed)
            }
        }
    }

    func updateRule(_ rule: RSSAutoRule) {
        guard let idx = rules.firstIndex(where: { $0.id == rule.id }) else { return }
        rules[idx] = rule
        saveState()
    }

    func removeRule(id: UUID) {
        rules.removeAll { $0.id == id }
        saveState()
    }

    func matchingArticles(for rule: RSSAutoRule) -> [(feed: FeedSubscription, article: FeedEntry)] {
        var matches: [(FeedSubscription, FeedEntry)] = []
        for feed in feeds {
            if !rule.affectedFeedIDs.isEmpty && !rule.affectedFeedIDs.contains(feed.id) {
                continue
            }
            for article in feed.articles where RSSRuleMatcher.matches(rule: rule, article: article) {
                matches.append((feed, article))
            }
        }
        return matches
    }

    func addCookie(domain: String, header: String) {
        let trimmedDomain = domain.trimmingCharacters(in: .whitespacesAndNewlines)
        let trimmedHeader = header.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmedDomain.isEmpty, !trimmedHeader.isEmpty else { return }
        cookies.append(RSSCookie(domain: trimmedDomain, cookieHeader: trimmedHeader))
        saveState()
    }

    func removeCookie(id: UUID) {
        cookies.removeAll { $0.id == id }
        saveState()
    }

    func evaluateRules(for feed: FeedSubscription) {
        guard feed.enabled, autoDownloadingEnabled else { return }
        let now = Date()
        for rIdx in rules.indices {
            let rule = rules[rIdx]
            guard rule.enabled else { continue }
            if !rule.affectedFeedIDs.isEmpty && !rule.affectedFeedIDs.contains(feed.id) {
                continue
            }
            for article in feed.articles {
                guard !downloadedArticleIDs.contains(article.id),
                      RSSRuleMatcher.matches(rule: rules[rIdx], article: article, now: now) else {
                    continue
                }
                let layout = ContentLayout(rawValue: rule.contentLayout) ?? .original
                let options = AddOptions(
                    savePath: rule.savePath.isEmpty ? AppSettings.shared.defaultSavePath : rule.savePath,
                    category: rule.assignedCategory.isEmpty ? nil : rule.assignedCategory,
                    tags: rule.assignedTags,
                    startAutomatically: !rule.addStopped,
                    sequentialDownload: rule.sequential,
                    contentLayout: layout
                )
                submit(article, feedID: feed.id, options: options, rule: rule)
            }
        }
    }

    // MARK: Persistence & Timer

    private func rescheduleTimer() {
        timerTask?.cancel()
        timerTask = nil
        guard fetchingEnabled else { return }
        let minutes = max(1, refreshIntervalMinutes)
        timerTask = Task { [weak self] in
            while !Task.isCancelled {
                try? await Task.sleep(for: .seconds(minutes * 60))
                guard !Task.isCancelled else { return }
                await self?.refreshAllFeeds()
            }
        }
    }

    private func loadState() {
        guard let data = try? Data(contentsOf: stateURL),
              let state = try? JSONDecoder().decode(PersistedState.self, from: data) else {
            return
        }
        feeds = state.feeds
        rules = state.rules
        cookies = state.cookies
        downloadedArticleIDs = state.downloadedArticleIDs
    }

    func saveState() {
        let state = PersistedState(
            feeds: feeds,
            rules: rules,
            cookies: cookies,
            downloadedArticleIDs: downloadedArticleIDs
        )
        let parent = stateURL.deletingLastPathComponent()
        try? FileManager.default.createDirectory(at: parent, withIntermediateDirectories: true)
        if let data = try? JSONEncoder().encode(state) {
            try? data.write(to: stateURL, options: .atomic)
        }
    }
}
