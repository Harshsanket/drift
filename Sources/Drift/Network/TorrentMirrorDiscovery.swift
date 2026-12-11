// SPDX-License-Identifier: GPL-3.0-only
import Foundation

/// Probes known HTTP mirror patterns (direct `.torrent` parent directories and
/// Internet Archive item pages) and attaches verified web seeds automatically.
enum TorrentMirrorDiscovery {
    static func candidateWebSeeds(sourceURL: String?, comment: String? = nil) -> [String] {
        var candidates: [String] = []

        if let sourceURL, let url = URL(string: sourceURL),
           let scheme = url.scheme?.lowercased(), scheme == "http" || scheme == "https" {
            if url.path.lowercased().hasSuffix(".torrent") {
                let dir = url.deletingLastPathComponent().absoluteString
                let normalized = dir.hasSuffix("/") ? dir : dir + "/"
                if !candidates.contains(normalized) {
                    candidates.append(normalized)
                }
            }
            if let archive = archiveDownloadURL(from: sourceURL), !candidates.contains(archive) {
                candidates.append(archive)
            }
        }

        if let comment, let archive = archiveDownloadURL(from: comment), !candidates.contains(archive) {
            candidates.append(archive)
        }

        return candidates
    }

    static func archiveDownloadURL(from text: String) -> String? {
        guard let regex = try? NSRegularExpression(
            pattern: #"https?://archive\.org/details/([A-Za-z0-9._-]+)"#,
            options: [.caseInsensitive]
        ),
        let match = regex.firstMatch(in: text, range: NSRange(text.startIndex..., in: text)),
        let range = Range(match.range(at: 1), in: text) else {
            return nil
        }
        return "https://archive.org/download/\(text[range])/"
    }

    static func probeAndAttach(
        hash: String,
        candidates: [String],
        engine: any TorrentEngine,
        session: URLSession = .shared
    ) async {
        guard !candidates.isEmpty else { return }
        let existing = Set(await engine.webSeedURLs(id: hash))
        var discovered: [String] = []

        for candidate in candidates where !existing.contains(candidate) {
            guard let url = URL(string: candidate) else { continue }
            var req = URLRequest(url: url, timeoutInterval: 4)
            req.httpMethod = "HEAD"
            if let (_, resp) = try? await session.data(for: req),
               let http = resp as? HTTPURLResponse,
               (200..<400).contains(http.statusCode) {
                discovered.append(candidate)
            }
        }

        if !discovered.isEmpty {
            engine.addWebSeeds(id: hash, urls: discovered)
            writeProbeLog("[booster] auto-discovered web seeds for \(hash.prefix(12)): \(discovered.joined(separator: ", "))")
        }
    }
}
