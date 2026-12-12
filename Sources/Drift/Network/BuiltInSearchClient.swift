// SPDX-License-Identifier: GPL-3.0-only
import Foundation

/// Built-in native torrent search across public index endpoints so Search works
/// out of the box without Jackett, Prowlarr, or external `.py` plugins.
final class BuiltInSearchClient: Sendable {
    private let session: URLSession

    init(session: URLSession = URLSession(configuration: .ephemeral)) {
        self.session = session
    }

    static func search(query: String, category: String) async throws -> [SearchResult] {
        let session = try TunnelProxy.makeSession()
        defer { session.finishTasksAndInvalidate() }
        return try await BuiltInSearchClient(session: session).search(query: query, category: category)
    }

    private enum SourceOutcome: Sendable {
        case results([SearchResult])
        case failed(Error)
    }

    func search(query: String, category: String) async throws -> [SearchResult] {
        let trimmed = query.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else { return [] }

        let sources: [@Sendable (String) async -> SourceOutcome] = [
            { q in await Self.outcome { try await self.searchApibay(query: q) } },
            { q in await Self.outcome { try await self.searchYTS(query: q) } },
            { q in await Self.outcome { try await self.searchNyaa(query: q) } },
            { q in await Self.outcome { try await self.searchSolidTorrents(query: q) } },
        ]

        var allResults: [SearchResult] = []
        var failures: [Error] = []

        await withTaskGroup(of: SourceOutcome.self) { group in
            for source in sources {
                group.addTask { await source(trimmed) }
            }
            for await outcome in group {
                switch outcome {
                case .results(let rows):
                    allResults.append(contentsOf: rows)
                case .failed(let error):
                    failures.append(error)
                }
            }
        }

        if allResults.isEmpty, failures.count == sources.count, let first = failures.first {
            throw first
        }

        return allResults.sorted { lhs, rhs in
            lhs.seeders == rhs.seeders
                ? lhs.fileName.localizedCaseInsensitiveCompare(rhs.fileName) == .orderedAscending
                : lhs.seeders > rhs.seeders
        }
    }

    private static func outcome(_ work: () async throws -> [SearchResult]) async -> SourceOutcome {
        do {
            return .results(try await work())
        } catch {
            return .failed(error)
        }
    }

    // MARK: - Individual sources

    private func searchApibay(query: String) async throws -> [SearchResult] {
        guard let url = Self.url("https://apibay.org/q.php", queryItems: [("q", query), ("cat", "0")]) else {
            return []
        }
        let data = try await fetch(url)
        return Self.parseApibay(data)
    }

    private func searchYTS(query: String) async throws -> [SearchResult] {
        guard let url = Self.url(
            "https://yts.mx/api/v2/list_movies.json",
            queryItems: [("query_term", query), ("limit", "25")]
        ) else {
            return []
        }
        let data = try await fetch(url)
        return Self.parseYTS(data)
    }

    private func searchNyaa(query: String) async throws -> [SearchResult] {
        guard let url = Self.url(
            "https://nyaa.si/",
            queryItems: [("page", "rss"), ("q", query), ("c", "0_0"), ("f", "0")]
        ) else {
            return []
        }
        let data = try await fetch(url)
        return Self.parseNyaaRSS(data)
    }

    private func searchSolidTorrents(query: String) async throws -> [SearchResult] {
        guard let url = Self.url(
            "https://solidtorrents.to/api/v1/search",
            queryItems: [("q", query), ("category", "all"), ("sort", "seeders")]
        ) else {
            return []
        }
        let data = try await fetch(url)
        return Self.parseSolidTorrents(data)
    }

    // MARK: - Parsers (internal for testing)

    static func parseApibay(_ data: Data) -> [SearchResult] {
        guard let rows = try? JSONSerialization.jsonObject(with: data) as? [[String: Any]] else {
            return []
        }
        return rows.compactMap { row in
            let id = stringValue(row["id"]) ?? ""
            let name = stringValue(row["name"]) ?? ""
            let hash = stringValue(row["info_hash"]) ?? ""
            guard id != "0",
                  !name.isEmpty,
                  let magnet = magnetURI(infoHash: hash, name: name) else {
                return nil
            }
            let size = int64Value(row["size"]) ?? 0
            let seeders = int64Value(row["seeders"]) ?? 0
            let leechers = int64Value(row["leechers"]) ?? 0
            let site = id.isEmpty ? "https://thepiratebay.org" : "https://thepiratebay.org/description.php?id=\(id)"
            return SearchResult(
                fileName: name,
                fileURL: magnet,
                fileSize: size,
                seeders: seeders,
                leechers: leechers,
                siteURL: site,
                engineName: "The Pirate Bay"
            )
        }
    }

    static func parseYTS(_ data: Data) -> [SearchResult] {
        guard let root = try? JSONSerialization.jsonObject(with: data) as? [String: Any],
              let payload = root["data"] as? [String: Any],
              let movies = payload["movies"] as? [[String: Any]] else {
            return []
        }
        var results: [SearchResult] = []
        for movie in movies {
            let title = stringValue(movie["title_long"]) ?? stringValue(movie["title"]) ?? ""
            guard !title.isEmpty else { continue }
            let movieURL = stringValue(movie["url"]) ?? "https://yts.mx"
            let torrents = movie["torrents"] as? [[String: Any]] ?? []
            for entry in torrents {
                let hash = stringValue(entry["hash"]) ?? ""
                let quality = stringValue(entry["quality"]) ?? ""
                let type = stringValue(entry["type"]) ?? ""
                let suffix = [quality, type].filter { !$0.isEmpty }.joined(separator: " ")
                let displayName = suffix.isEmpty ? title : "\(title) [\(suffix)]"
                guard let magnet = magnetURI(infoHash: hash, name: displayName) else { continue }
                results.append(SearchResult(
                    fileName: displayName,
                    fileURL: magnet,
                    fileSize: int64Value(entry["size_bytes"]) ?? 0,
                    seeders: int64Value(entry["seeds"]) ?? 0,
                    leechers: int64Value(entry["peers"]) ?? 0,
                    siteURL: movieURL,
                    engineName: "YTS"
                ))
            }
        }
        return results
    }

    static func parseNyaaRSS(_ data: Data) -> [SearchResult] {
        guard let document = try? XMLDocument(data: data, options: [.nodeLoadExternalEntitiesNever]),
              let channel = document.rootElement()?.elements(forName: "channel").first else {
            return []
        }
        return channel.elements(forName: "item").compactMap { item in
            let title = item.elements(forName: "title").first?.stringValue?.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
            guard !title.isEmpty else { return nil }
            let hash = childValue(item, localName: "infoHash") ?? ""
            let link = item.elements(forName: "link").first?.stringValue?.trimmingCharacters(in: .whitespacesAndNewlines)
            let guid = item.elements(forName: "guid").first?.stringValue?.trimmingCharacters(in: .whitespacesAndNewlines)
            let fileURL = magnetURI(infoHash: hash, name: title) ?? link
            guard let fileURL, !fileURL.isEmpty else { return nil }
            let seeders = Int64(childValue(item, localName: "seeders") ?? "") ?? 0
            let leechers = Int64(childValue(item, localName: "leechers") ?? "") ?? 0
            let size = parseHumanSize(childValue(item, localName: "size") ?? "")
            return SearchResult(
                fileName: title,
                fileURL: fileURL,
                fileSize: size,
                seeders: seeders,
                leechers: leechers,
                siteURL: guid ?? "https://nyaa.si",
                engineName: "Nyaa"
            )
        }
    }

    static func parseSolidTorrents(_ data: Data) -> [SearchResult] {
        guard let root = try? JSONSerialization.jsonObject(with: data) as? [String: Any],
              let rows = root["results"] as? [[String: Any]] else {
            return []
        }
        return rows.compactMap { row in
            let title = stringValue(row["title"]) ?? ""
            guard !title.isEmpty else { return nil }
            let magnet = stringValue(row["magnet"])
                ?? (stringValue(row["infohash"]).flatMap { magnetURI(infoHash: $0, name: title) })
            guard let magnet else { return nil }
            let swarm = row["swarm"] as? [String: Any]
            let seeders = int64Value(swarm?["seeders"]) ?? int64Value(row["seeders"]) ?? 0
            let leechers = int64Value(swarm?["leechers"]) ?? int64Value(row["leechers"]) ?? 0
            let id = stringValue(row["_id"]) ?? ""
            let site = id.isEmpty ? "https://solidtorrents.to" : "https://solidtorrents.to/torrents/\(id)"
            return SearchResult(
                fileName: title,
                fileURL: magnet,
                fileSize: int64Value(row["size"]) ?? 0,
                seeders: seeders,
                leechers: leechers,
                siteURL: site,
                engineName: "SolidTorrents"
            )
        }
    }

    // MARK: - Helpers

    private func fetch(_ url: URL) async throws -> Data {
        var request = URLRequest(url: url)
        request.timeoutInterval = 12
        request.cachePolicy = .reloadIgnoringLocalCacheData
        request.setValue("Drift/1.0", forHTTPHeaderField: "User-Agent")
        let (data, response) = try await session.data(for: request)
        guard let http = response as? HTTPURLResponse, (200..<300).contains(http.statusCode) else {
            throw URLError(.badServerResponse)
        }
        return data
    }

    static func magnetURI(infoHash: String, name: String) -> String? {
        let cleaned = infoHash.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
        let isValidHex = cleaned.count == 40 && cleaned.allSatisfy { $0.isHexDigit }
        let isValidBase32 = cleaned.count == 32 && cleaned.allSatisfy { ("a"..."z").contains($0) || ("2"..."7").contains($0) }
        guard (isValidHex || isValidBase32), cleaned != String(repeating: "0", count: 40) else {
            return nil
        }
        var allowed = CharacterSet.urlQueryAllowed
        allowed.remove(charactersIn: "+&=#")
        let encodedName = name.addingPercentEncoding(withAllowedCharacters: allowed) ?? name
        let trackers = [
            "udp://tracker.opentrackr.org:1337/announce",
            "udp://open.stealth.si:80/announce",
            "udp://tracker.torrent.eu.org:451/announce",
        ]
        let trackerParams = trackers
            .compactMap { $0.addingPercentEncoding(withAllowedCharacters: allowed) }
            .map { "tr=\($0)" }
            .joined(separator: "&")
        return "magnet:?xt=urn:btih:\(cleaned)&dn=\(encodedName)&\(trackerParams)"
    }

    static func parseHumanSize(_ text: String) -> Int64 {
        let parts = text.trimmingCharacters(in: .whitespacesAndNewlines).split(separator: " ")
        guard let rawNumber = parts.first, let value = Double(rawNumber) else { return -1 }
        let unit = parts.dropFirst().first?.lowercased() ?? "b"
        let multiplier: Double
        switch unit {
        case "kb", "kib": multiplier = 1024
        case "mb", "mib": multiplier = 1024 * 1024
        case "gb", "gib": multiplier = 1024 * 1024 * 1024
        case "tb", "tib": multiplier = 1024 * 1024 * 1024 * 1024
        default: multiplier = 1
        }
        return Int64((value * multiplier).rounded())
    }

    private static func childValue(_ element: XMLElement, localName: String) -> String? {
        element.children?
            .compactMap { $0 as? XMLElement }
            .first { $0.localName == localName || $0.name == localName }?
            .stringValue?
            .trimmingCharacters(in: .whitespacesAndNewlines)
    }

    private static func url(_ base: String, queryItems: [(String, String)]) -> URL? {
        guard var components = URLComponents(string: base) else { return nil }
        var allowed = CharacterSet.urlQueryAllowed
        allowed.remove(charactersIn: "+&=#")
        components.percentEncodedQuery = queryItems
            .map { key, value in
                let k = key.addingPercentEncoding(withAllowedCharacters: allowed) ?? key
                let v = value.addingPercentEncoding(withAllowedCharacters: allowed) ?? value
                return "\(k)=\(v)"
            }
            .joined(separator: "&")
        return components.url
    }

    private static func stringValue(_ value: Any?) -> String? {
        if let str = value as? String, !str.isEmpty { return str }
        if let num = value as? NSNumber { return num.stringValue }
        return nil
    }

    private static func int64Value(_ value: Any?) -> Int64? {
        if let num = value as? NSNumber { return num.int64Value }
        if let str = value as? String, let parsed = Int64(str) { return parsed }
        return nil
    }
}
