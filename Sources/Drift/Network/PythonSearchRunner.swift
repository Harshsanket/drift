// SPDX-License-Identifier: GPL-3.0-only
import Foundation

enum PythonRunnerError: LocalizedError {
    case pythonNotInstalled
    case invalidScript(String)
    case executionFailed(String)

    var errorDescription: String? {
        switch self {
        case .pythonNotInstalled:
            "Python 3 was not found on this Mac. Install Xcode Command Line Tools or Python 3 to run .py plugins."
        case .invalidScript(let reason):
            reason
        case .executionFailed(let message):
            message
        }
    }
}

struct PythonPluginMetadata: Equatable, Sendable {
    var name: String
    var version: String
    var siteURL: String
}

/// Executes user-installed qBittorrent-compatible `.py` search engine scripts
/// using a sandboxed Python shim (`novaprinter` + `helpers`) and normalizes
/// emitted rows into `SearchResult`.
enum PythonSearchRunner {
    static func findPythonExecutable() -> URL? {
        let candidates = [
            "/usr/bin/python3",
            "/opt/homebrew/bin/python3",
            "/usr/local/bin/python3",
        ]
        return candidates
            .map { URL(fileURLWithPath: $0) }
            .first { FileManager.default.isExecutableFile(atPath: $0.path) }
    }

    /// Extracts display metadata from a `.py` plugin without executing it.
    static func extractMetadata(fromScriptText text: String, fallbackName: String) -> PythonPluginMetadata {
        let cleanFallback = fallbackName
            .replacingOccurrences(of: "_", with: " ")
            .trimmingCharacters(in: .whitespacesAndNewlines)

        let version = firstRegexCapture(
            in: text,
            pattern: #"(?im)^#\s*VERSION\s*:\s*([0-9]+(?:\.[0-9]+)*)"#
        ) ?? firstRegexCapture(
            in: text,
            pattern: #"(?m)^\s*version\s*=\s*['"]([^'"]+)['"]"#
        ) ?? "1.0"

        let name = firstRegexCapture(
            in: text,
            pattern: #"(?m)^\s*name\s*=\s*['"]([^'"]+)['"]"#
        ) ?? (cleanFallback.isEmpty ? "Python Plugin" : cleanFallback)

        let siteURL = firstRegexCapture(
            in: text,
            pattern: #"(?m)^\s*url\s*=\s*['"](https?://[^'"]+)['"]"#
        ) ?? ""

        return PythonPluginMetadata(name: name, version: version, siteURL: siteURL)
    }

    static func validateScriptText(_ text: String) throws {
        let trimmed = text.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else {
            throw PythonRunnerError.invalidScript("The selected Python plugin file is empty.")
        }
        guard !text.utf8.contains(0) else {
            throw PythonRunnerError.invalidScript("The selected file is not valid UTF-8 Python text.")
        }
        let looksLikeEngine = text.contains("def search(")
            || text.contains("novaprinter")
            || text.contains("prettyPrinter")
        guard looksLikeEngine else {
            throw PythonRunnerError.invalidScript("This .py file does not look like a search engine plugin (missing `search(...)` or `novaprinter`).")
        }
    }

    static func run(
        scriptURL: URL,
        pluginName: String,
        query: String,
        category: String,
        pythonOverride: URL? = nil,
        timeoutSeconds: TimeInterval = 20
    ) async throws -> [SearchResult] {
        guard let python = pythonOverride ?? findPythonExecutable() else {
            throw PythonRunnerError.pythonNotInstalled
        }
        if TunnelProxy.isRequired, TunnelProxy.activeRelayPort == nil {
            throw TunnelProxy.RouteError.tunnelUnavailable
        }
        let proxyURL = TunnelProxy.isRequired
            ? TunnelProxy.activeRelayPort.map { "http://127.0.0.1:\($0)" }
            : nil

        let shimDir = try ensureShimDirectory()
        let process = Process()
        process.executableURL = python
        process.arguments = [
            "-B",
            "-I",
            shimDir.appendingPathComponent("drift_runner.py").path,
            scriptURL.path,
            query,
            category.isEmpty ? "all" : category,
        ]
        var env = ProcessInfo.processInfo.environment
        env["PYTHONPATH"] = shimDir.path
        env["PYTHONDONTWRITEBYTECODE"] = "1"
        env["PYTHONIOENCODING"] = "utf-8"
        if let proxyURL {
            env["HTTP_PROXY"] = proxyURL
            env["HTTPS_PROXY"] = proxyURL
            env["http_proxy"] = proxyURL
            env["https_proxy"] = proxyURL
        }
        process.environment = env

        let stdoutPipe = Pipe()
        let stderrPipe = Pipe()
        process.standardOutput = stdoutPipe
        process.standardError = stderrPipe
        process.standardInput = FileHandle.nullDevice

        final class Box: @unchecked Sendable {
            var process: Process?
        }
        let box = Box()
        box.process = process

        return try await withTaskCancellationHandler {
            try await withCheckedThrowingContinuation { continuation in
                DispatchQueue.global(qos: .userInitiated).async {
                    do {
                        try process.run()
                    } catch {
                        continuation.resume(throwing: PythonRunnerError.executionFailed(error.localizedDescription))
                        return
                    }

                    let timer = DispatchSource.makeTimerSource(queue: DispatchQueue.global(qos: .utility))
                    timer.schedule(deadline: .now() + timeoutSeconds)
                    timer.setEventHandler {
                        if process.isRunning {
                            process.terminate()
                        }
                    }
                    timer.resume()

                    let outData = stdoutPipe.fileHandleForReading.readDataToEndOfFile()
                    let errData = stderrPipe.fileHandleForReading.readDataToEndOfFile()
                    process.waitUntilExit()
                    timer.cancel()

                    if Task.isCancelled {
                        continuation.resume(throwing: CancellationError())
                        return
                    }

                    let results = parseOutput(outData, fallbackEngine: pluginName)
                    if process.terminationStatus != 0 && results.isEmpty {
                        let stderrText = String(decoding: errData, as: UTF8.self)
                            .trimmingCharacters(in: .whitespacesAndNewlines)
                        let detail = stderrText.isEmpty
                            ? "Plugin exited with code \(process.terminationStatus)."
                            : stderrText
                        continuation.resume(throwing: PythonRunnerError.executionFailed(detail))
                        return
                    }
                    continuation.resume(returning: results)
                }
            }
        } onCancel: {
            if let running = box.process, running.isRunning {
                running.terminate()
            }
        }
    }

    static func parseOutput(_ data: Data, fallbackEngine: String) -> [SearchResult] {
        let text = String(decoding: data, as: UTF8.self)
        var results: [SearchResult] = []
        for rawLine in text.split(whereSeparator: \.isNewline) {
            let line = rawLine.trimmingCharacters(in: .whitespacesAndNewlines)
            guard line.hasPrefix("{"),
                  let lineData = line.data(using: .utf8),
                  let obj = try? JSONSerialization.jsonObject(with: lineData) as? [String: Any] else {
                continue
            }
            let name = (obj["name"] as? String)?.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
            let link = (obj["link"] as? String)?.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
            guard !name.isEmpty, !link.isEmpty else { continue }
            let size = parseSize(obj["size"])
            let seeds = parseInt64(obj["seeds"]) ?? 0
            let leech = parseInt64(obj["leech"]) ?? 0
            let site = (obj["desc_link"] as? String).flatMap { $0.isEmpty ? nil : $0 }
                ?? (obj["engine_url"] as? String)
                ?? ""
            let engine = (obj["engine_name"] as? String).flatMap { $0.isEmpty ? nil : $0 } ?? fallbackEngine
            results.append(SearchResult(
                fileName: name,
                fileURL: link,
                fileSize: size,
                seeders: seeds,
                leechers: leech,
                siteURL: site,
                engineName: engine
            ))
        }
        return results
    }

    private static func parseInt64(_ value: Any?) -> Int64? {
        if let num = value as? NSNumber { return num.int64Value }
        if let str = value as? String { return Int64(str.trimmingCharacters(in: .whitespacesAndNewlines)) }
        return nil
    }

    private static func parseSize(_ value: Any?) -> Int64 {
        if let num = value as? NSNumber { return num.int64Value }
        if let str = value as? String {
            let trimmed = str.trimmingCharacters(in: .whitespacesAndNewlines)
            if let raw = Int64(trimmed) { return raw }
            return BuiltInSearchClient.parseHumanSize(trimmed)
        }
        return -1
    }

    private static func firstRegexCapture(in text: String, pattern: String) -> String? {
        guard let regex = try? NSRegularExpression(pattern: pattern) else { return nil }
        let range = NSRange(text.startIndex..<text.endIndex, in: text)
        guard let match = regex.firstMatch(in: text, range: range),
              match.numberOfRanges > 1,
              let capture = Range(match.range(at: 1), in: text) else {
            return nil
        }
        let value = String(text[capture]).trimmingCharacters(in: .whitespacesAndNewlines)
        return value.isEmpty ? nil : value
    }

    private static func ensureShimDirectory() throws -> URL {
        let support = FileManager.default.urls(for: .applicationSupportDirectory, in: .userDomainMask).first
            ?? FileManager.default.temporaryDirectory
        let shimDir = support.appendingPathComponent("Drift/plugins/.shim", isDirectory: true)
        try FileManager.default.createDirectory(at: shimDir, withIntermediateDirectories: true)

        try novaprinterSource.write(
            to: shimDir.appendingPathComponent("novaprinter.py"),
            atomically: true,
            encoding: .utf8
        )
        try helpersSource.write(
            to: shimDir.appendingPathComponent("helpers.py"),
            atomically: true,
            encoding: .utf8
        )
        try runnerSource.write(
            to: shimDir.appendingPathComponent("drift_runner.py"),
            atomically: true,
            encoding: .utf8
        )
        return shimDir
    }

    private static let novaprinterSource = """
    import json
    import sys

    def anySizeToBytes(size_string):
        if isinstance(size_string, (int, float)):
            return int(size_string)
        text = str(size_string or "").strip()
        if not text:
            return -1
        try:
            return int(float(text))
        except ValueError:
            pass
        parts = text.split()
        try:
            val = float(parts[0].replace(",", ""))
        except (ValueError, IndexError):
            return -1
        unit = parts[1].lower() if len(parts) > 1 else "b"
        mult = {
            "b": 1,
            "kb": 1024, "kib": 1024, "k": 1024,
            "mb": 1024**2, "mib": 1024**2, "m": 1024**2,
            "gb": 1024**3, "gib": 1024**3, "g": 1024**3,
            "tb": 1024**4, "tib": 1024**4, "t": 1024**4,
        }.get(unit, 1)
        return int(round(val * mult))

    def prettyPrinter(dictionary):
        if not isinstance(dictionary, dict):
            return
        payload = {
            "link": str(dictionary.get("link", "")),
            "name": str(dictionary.get("name", "")),
            "size": anySizeToBytes(dictionary.get("size", -1)),
            "seeds": int(dictionary.get("seeds", -1) or 0),
            "leech": int(dictionary.get("leech", -1) or 0),
            "engine_url": str(dictionary.get("engine_url", "")),
            "desc_link": str(dictionary.get("desc_link", "")),
        }
        sys.stdout.write(json.dumps(payload, ensure_ascii=False) + "\\n")
        sys.stdout.flush()
    """

    private static let helpersSource = """
    import gzip
    import html
    import io
    import os
    import tempfile
    import urllib.parse
    import urllib.request

    headers = {"User-Agent": "Mozilla/5.0 (Macintosh; Intel Mac OS X 10_15_7) AppleWebKit/537.36"}

    def htmlentitydecode(s):
        return html.unescape(s or "")

    def _build_opener():
        proxy = os.environ.get("HTTPS_PROXY") or os.environ.get("HTTP_PROXY")
        if proxy:
            return urllib.request.build_opener(
                urllib.request.ProxyHandler({"http": proxy, "https": proxy})
            )
        return urllib.request.build_opener()

    def retrieve_url(url, custom_headers=None):
        req_headers = dict(headers)
        if isinstance(custom_headers, dict):
            req_headers.update(custom_headers)
        req = urllib.request.Request(url, headers=req_headers)
        opener = _build_opener()
        with opener.open(req, timeout=15) as resp:
            raw = resp.read()
            encoding = (resp.headers.get("Content-Encoding") or "").lower()
            if "gzip" in encoding:
                raw = gzip.GzipFile(fileobj=io.BytesIO(raw)).read()
            return raw.decode("utf-8", errors="replace")

    def download_file(url, referer=None):
        req_headers = dict(headers)
        if referer:
            req_headers["Referer"] = referer
        req = urllib.request.Request(url, headers=req_headers)
        opener = _build_opener()
        with opener.open(req, timeout=15) as resp:
            raw = resp.read()
        fd, path = tempfile.mkstemp(prefix="drift_plugin_")
        with os.fdopen(fd, "wb") as handle:
            handle.write(raw)
        return path + " " + url
    """

    private static let runnerSource = """
    import importlib.util
    import inspect
    import os
    import sys

    SHIM_DIR = os.path.dirname(os.path.abspath(__file__))
    if SHIM_DIR not in sys.path:
        sys.path.insert(0, SHIM_DIR)

    def main():
        if len(sys.argv) < 3:
            sys.exit(2)
        script_path = sys.argv[1]
        query = sys.argv[2]
        category = sys.argv[3] if len(sys.argv) > 3 else "all"

        script_dir = os.path.dirname(os.path.abspath(script_path))
        if script_dir not in sys.path:
            sys.path.insert(0, script_dir)

        spec = importlib.util.spec_from_file_location("drift_user_engine", script_path)
        if spec is None or spec.loader is None:
            raise RuntimeError("Unable to load plugin script.")
        module = importlib.util.module_from_spec(spec)
        spec.loader.exec_module(module)

        engine_cls = None
        for _, obj in inspect.getmembers(module, inspect.isclass):
            if obj.__module__ == module.__name__ and hasattr(obj, "search") and callable(getattr(obj, "search")):
                engine_cls = obj
                break
        if engine_cls is None:
            raise RuntimeError("No search engine class with a search() method found in plugin.")

        instance = engine_cls()
        try:
            instance.search(query, category)
        except TypeError:
            instance.search(query)

    if __name__ == "__main__":
        main()
    """
}
