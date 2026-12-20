// SPDX-License-Identifier: GPL-3.0-only
import Foundation

final class IndexerRedirectPolicy: NSObject, URLSessionTaskDelegate {
    static func matches(_ target: URL?, origin: URL?) -> Bool {
        guard let target, let origin, let scheme = origin.scheme?.lowercased(),
              scheme == "http" || scheme == "https", target.scheme?.lowercased() == scheme,
              let host = origin.host, !host.isEmpty, target.host?.lowercased() == host.lowercased(),
              target.user == nil, target.password == nil else { return false }
        let standard = scheme == "https" ? 443 : 80
        return (target.port ?? standard) == (origin.port ?? standard)
    }

    func urlSession(_ session: URLSession, task: URLSessionTask,
                    willPerformHTTPRedirection response: HTTPURLResponse,
                    newRequest request: URLRequest,
                    completionHandler: @escaping @Sendable (URLRequest?) -> Void) {
        completionHandler(Self.matches(request.url, origin: task.originalRequest?.url) ? request : nil)
    }
}

enum ExternalSearchError: LocalizedError {
    case invalidConfiguration
    case invalidURL
    case badStatus(Int)
    case invalidResponse

    var errorDescription: String? {
        switch self {
        case .invalidConfiguration: "Jackett/Prowlarr is not configured."
        case .invalidURL: "The external search URL is invalid."
        case .badStatus(401), .badStatus(403): "The search provider refused the request. Check the API key in Search Settings."
        case .badStatus(let code): "External search returned HTTP \(code)."
        case .invalidResponse: "External search returned an unexpected response."
        }
    }
}

struct InstalledIndexer: Decodable, Identifiable, Equatable, Sendable {
    let id: Int
    let name: String
    let enable: Bool
}

/// Native Jackett/Prowlarr search (EMBEDDED-ENGINE.md §7). No GPL Python
/// search plugins are executed or bundled; results are normalized into the
/// app's existing `SearchResult` model and handed back to the embedded engine.
final class ExternalSearchClient {
    private let session: URLSession

    init(session: URLSession = URLSession(configuration: .ephemeral)) {
        self.session = session
    }

    /// Strip `apikey` values from a URL before it can reach a log or probe.
    static func redactAPIKey(_ url: String) -> String {
        guard var components = URLComponents(string: url) else { return url }
        if let items = components.queryItems,
           items.contains(where: { $0.name.lowercased() == "apikey" }) {
            components.queryItems = items.map { item in
                item.name.lowercased() == "apikey"
                    ? URLQueryItem(name: item.name, value: "REDACTED")
                    : item
            }
        }
        return components.url?.absoluteString ?? url
    }

    static func installedIndexers(configuration: ExternalSearchConfiguration) async throws -> [InstalledIndexer] {
        let session = try TunnelProxy.makeSession()
        defer { session.finishTasksAndInvalidate() }
        return try await ExternalSearchClient(session: session).installedIndexers(configuration: configuration)
    }

    func installedIndexers(configuration: ExternalSearchConfiguration) async throws -> [InstalledIndexer] {
        guard !configuration.apiKey.isEmpty else { throw ExternalSearchError.invalidConfiguration }
        guard let base = configuration.validatedBaseURL else { throw ExternalSearchError.invalidURL }
        let prefersProwlarr = configuration.providerHint == "Prowlarr"
        let indexers: [InstalledIndexer]
        do {
            indexers = try await loadIndexers(base: base, apiKey: configuration.apiKey, prowlarr: prefersProwlarr)
        } catch ExternalSearchError.badStatus(404) {
            indexers = try await loadIndexers(base: base, apiKey: configuration.apiKey, prowlarr: !prefersProwlarr)
        }
        return indexers.sorted { $0.name.localizedStandardCompare($1.name) == .orderedAscending }
    }

    private func loadIndexers(base: URL, apiKey: String, prowlarr: Bool) async throws -> [InstalledIndexer] {
        if prowlarr {
            let data = try await fetch(base.appendingPathComponent("api/v1/indexer"), apiKey: apiKey)
            return try JSONDecoder().decode([InstalledIndexer].self, from: data)
        }

        guard let url = Self.url(
            base.appendingPathComponent("api/v2.0/indexers/all/results/torznab/api"),
            queryItems: [
                ("apikey", apiKey),
                ("t", "indexers"),
                ("configured", "true"),
            ]
        ) else { throw ExternalSearchError.invalidURL }
        let document = try XMLDocument(data: await fetch(url), options: [.nodeLoadExternalEntitiesNever])
        guard let root = document.rootElement(), root.name == "indexers" else {
            throw ExternalSearchError.invalidResponse
        }
        return root.elements(forName: "indexer").enumerated().map { offset, element in
            let name = element.elements(forName: "title").first?.stringValue
                ?? element.attribute(forName: "id")?.stringValue
                ?? "Unknown indexer"
            return InstalledIndexer(id: offset, name: name, enable: true)
        }
    }

    func search(
        configuration: ExternalSearchConfiguration,
        query: String,
        category: String
    ) async throws -> [SearchResult] {
        guard !configuration.apiKey.isEmpty else { throw ExternalSearchError.invalidConfiguration }
        guard let base = configuration.validatedBaseURL else { throw ExternalSearchError.invalidURL }

        let preferred = configuration.providerHint
        do {
            return try await search(provider: preferred, base: base, configuration: configuration,
                                    query: query, category: category)
        } catch ExternalSearchError.badStatus(404) where preferred == "Jackett" {
            return try await search(provider: "Prowlarr", base: base, configuration: configuration,
                                    query: query, category: category)
        } catch ExternalSearchError.badStatus(404) where preferred == "Prowlarr" {
            return try await search(provider: "Jackett", base: base, configuration: configuration,
                                    query: query, category: category)
        }
    }

    private func search(
        provider: String,
        base: URL,
        configuration: ExternalSearchConfiguration,
        query: String,
        category: String
    ) async throws -> [SearchResult] {
        if provider == "Prowlarr" {
            guard let url = Self.url(
                base.appendingPathComponent("api/v1/search"),
                queryItems: [
                    ("query", query),
                    ("type", "search"),
                ]
            ) else { throw ExternalSearchError.invalidURL }
            let data = try await fetch(url, apiKey: configuration.apiKey)
            return try parseProwlarr(data, configuration: configuration)
        }

        // Jackett's documented "all indexers" route. The shorter route is
        // accepted by some versions and used as a fallback.
        let paths = ["api/v2.0/indexers/all/results", "api/v2.0/all/results"]
        for path in paths {
            var items: [(String, String)] = [
                ("apikey", configuration.apiKey),
                ("Query", query),
            ]
            if category != "all", !category.isEmpty {
                items.append(("Category", category))
            }
            guard let url = Self.url(base.appendingPathComponent(path), queryItems: items) else {
                throw ExternalSearchError.invalidURL
            }
            do {
                let data = try await fetch(url)
                return try parseJackett(data, configuration: configuration)
            } catch ExternalSearchError.badStatus(404) {
                continue
            }
        }
        throw ExternalSearchError.badStatus(404)
    }

    private func fetch(_ url: URL, apiKey: String? = nil) async throws -> Data {
        var request = URLRequest(url: url)
        request.timeoutInterval = 20
        request.cachePolicy = .reloadIgnoringLocalCacheData
        // Prowlarr accepts the key as a header.
        request.setValue(apiKey, forHTTPHeaderField: "X-Api-Key")
        let (data, response) = try await session.data(for: request, delegate: IndexerRedirectPolicy())
        guard let http = response as? HTTPURLResponse else {
            throw ExternalSearchError.invalidResponse
        }
        guard http.statusCode == 200 else {
            throw ExternalSearchError.badStatus(http.statusCode)
        }
        return data
    }

    private func parseJackett(
        _ data: Data,
        configuration: ExternalSearchConfiguration
    ) throws -> [SearchResult] {
        let root = try JSONSerialization.jsonObject(with: data)
        let rows: [[String: Any]]
        if let object = root as? [String: Any], let results = object["Results"] as? [[String: Any]] {
            rows = results
        } else if let results = root as? [[String: Any]] {
            rows = results
        } else {
            throw ExternalSearchError.invalidResponse
        }

        return rows.compactMap { row in
            let title = string(row["Title"]) ?? string(row["title"]) ?? ""
            let magnet = string(row["MagnetUri"]) ?? string(row["magnetUri"])
            let link = string(row["Link"]) ?? string(row["link"])
            guard let rawURL = magnet ?? link,
                  let fileURL = authorized(rawURL, configuration: configuration)
            else { return nil }
            let details = string(row["Details"]) ?? string(row["details"])
            let tracker = string(row["Tracker"]) ?? string(row["tracker"])
            let guid = string(row["Guid"]) ?? string(row["guid"])
            let site = [details, tracker, guid]
                .compactMap { $0 }
                .first { $0.hasPrefix("http://") || $0.hasPrefix("https://") }
                ?? configuration.normalizedBaseURL
            return SearchResult(
                fileName: title.isEmpty ? "Untitled result" : title,
                fileURL: fileURL,
                fileSize: int64(row["Size"]) ?? int64(row["size"]) ?? 0,
                seeders: int64(row["Seeders"]) ?? int64(row["seeders"]) ?? 0,
                leechers: int64(row["Peers"]) ?? int64(row["leechers"]) ?? 0,
                siteURL: site,
                engineName: tracker ?? "Jackett"
            )
        }
        .sorted { lhs, rhs in
            lhs.seeders == rhs.seeders
                ? lhs.fileName.localizedCaseInsensitiveCompare(rhs.fileName) == .orderedAscending
                : lhs.seeders > rhs.seeders
        }
    }

    private func parseProwlarr(
        _ data: Data,
        configuration: ExternalSearchConfiguration
    ) throws -> [SearchResult] {
        guard let rows = try JSONSerialization.jsonObject(with: data) as? [[String: Any]] else {
            throw ExternalSearchError.invalidResponse
        }
        return rows.compactMap { row in
            let title = string(row["title"]) ?? string(row["Title"]) ?? ""
            let magnet = string(row["magnetUrl"]) ?? string(row["magnetUri"])
            let download = string(row["downloadUrl"]) ?? string(row["guid"])
            guard let rawURL = magnet ?? download,
                  let fileURL = authorized(rawURL, configuration: configuration)
            else { return nil }
            let siteCandidate = string(row["infoUrl"]) ?? string(row["guid"])
            let info = (siteCandidate?.hasPrefix("http://") == true
                        || siteCandidate?.hasPrefix("https://") == true)
                ? siteCandidate!
                : configuration.normalizedBaseURL
            let indexer = string(row["indexer"]) ?? string(row["indexerId"]) ?? "Prowlarr"
            let categoryName = (row["categories"] as? [[String: Any]])?
                .compactMap { string($0["name"]) }
                .first
            return SearchResult(
                fileName: title.isEmpty ? "Untitled result" : title,
                fileURL: fileURL,
                fileSize: int64(row["size"]) ?? 0,
                seeders: int64(row["seeders"]) ?? 0,
                leechers: int64(row["leechers"]) ?? 0,
                siteURL: info,
                engineName: categoryName.map { "\(indexer) · \($0)" } ?? indexer
            )
        }
        .sorted { lhs, rhs in
            lhs.seeders == rhs.seeders
                ? lhs.fileName.localizedCaseInsensitiveCompare(rhs.fileName) == .orderedAscending
                : lhs.seeders > rhs.seeders
        }
    }

    private static func encodeQueryComponent(_ value: String) -> String {
        var allowed = CharacterSet.urlQueryAllowed
        allowed.remove(charactersIn: "+&=#")
        return value.addingPercentEncoding(withAllowedCharacters: allowed) ?? value
    }

    private static func url(_ base: URL, queryItems: [(String, String)]) -> URL? {
        guard var components = URLComponents(url: base, resolvingAgainstBaseURL: false) else { return nil }
        components.percentEncodedQuery = queryItems
            .map { "\(encodeQueryComponent($0.0))=\(encodeQueryComponent($0.1))" }
            .joined(separator: "&")
        return components.url
    }

    /// Prowlarr/Jackett download URLs usually carry the API key already; add
    /// it for same-origin URLs that do not without altering existing encoding.
    private func authorized(
        _ raw: String,
        configuration: ExternalSearchConfiguration
    ) -> String? {
        guard let url = URL(string: raw) else { return nil }
        if url.scheme?.lowercased() == "magnet" { return raw }
        guard var components = URLComponents(url: url, resolvingAgainstBaseURL: false) else { return raw }
        let origin = URL(string: configuration.normalizedBaseURL)
        guard IndexerRedirectPolicy.matches(url, origin: origin),
              !(components.queryItems ?? []).contains(where: { $0.name.lowercased() == "apikey" })
        else {
            return raw
        }
        let pair = "apikey=\(Self.encodeQueryComponent(configuration.apiKey))"
        if let existing = components.percentEncodedQuery, !existing.isEmpty {
            components.percentEncodedQuery = "\(existing)&\(pair)"
        } else {
            components.percentEncodedQuery = pair
        }
        return components.url?.absoluteString ?? raw
    }

    private func string(_ value: Any?) -> String? {
        if let text = value as? String, !text.isEmpty { return text }
        return nil
    }

    private func int64(_ value: Any?) -> Int64? {
        if let number = value as? NSNumber { return number.int64Value }
        if let text = value as? String, let parsed = Int64(text) { return parsed }
        return nil
    }
}
