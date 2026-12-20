import XCTest
@testable import Drift

final class ExternalSearchTests: XCTestCase {
    private var session: URLSession!

    override func setUp() {
        super.setUp()
        let configuration = URLSessionConfiguration.ephemeral
        configuration.protocolClasses = [StubURLProtocol.self]
        session = URLSession(configuration: configuration)
    }

    override func tearDown() {
        StubURLProtocol.handler = nil
        session.invalidateAndCancel()
        session = nil
        super.tearDown()
    }

    func testJackettParsingAndRequestShape() async throws {
        StubURLProtocol.handler = { request in
            XCTAssertEqual(request.url?.path, "/api/v2.0/indexers/all/results")
            let items = URLComponents(url: request.url!, resolvingAgainstBaseURL: false)?.queryItems ?? []
            XCTAssertTrue(items.contains { $0.name == "apikey" && $0.value == "SENTINEL" })
            XCTAssertTrue(items.contains { $0.name == "Query" && $0.value == "ubuntu" })
            let body = """
            {"Results":[
              {"Title":"Ubuntu ISO","MagnetUri":"magnet:?xt=urn:btih:0123456789abcdef0123456789abcdef01234567","Size":123456,"Seeders":12,"Peers":3,"Tracker":"Example","Details":"https://example.test/details/1"},
              {"Title":"Smaller","Link":"https://example.test/file.torrent","Size":12,"Seeders":1,"Peers":0,"Tracker":"Other"}
            ]}
            """
            return (200, Data(body.utf8))
        }
        let client = ExternalSearchClient(session: session)
        let results = try await client.search(
            configuration: ExternalSearchConfiguration(
                baseURL: "http://127.0.0.1:9117",
                apiKey: "SENTINEL"
            ),
            query: "ubuntu",
            category: "all"
        )
        XCTAssertEqual(results.count, 2)
        XCTAssertEqual(results.first?.fileName, "Ubuntu ISO")
        XCTAssertEqual(results.first?.seeders, 12)
        XCTAssertEqual(results.first?.fileSize, 123456)
        XCTAssertEqual(results.first?.engineName, "Example")
        XCTAssertEqual(results.first?.siteURL, "https://example.test/details/1")
        XCTAssertEqual(results.last?.seeders, 1)
    }

    func testProwlarrParsingAndAPIKeyOnSameHostDownload() async throws {
        StubURLProtocol.handler = { request in
            XCTAssertEqual(request.url?.path, "/api/v1/search")
            let items = URLComponents(url: request.url!, resolvingAgainstBaseURL: false)?.queryItems ?? []
            XCTAssertEqual(request.value(forHTTPHeaderField: "X-Api-Key"), "SENTINEL")
            XCTAssertFalse(items.contains { $0.name == "apikey" })
            XCTAssertTrue(items.contains { $0.name == "query" && $0.value == "debian" })
            XCTAssertTrue(items.contains { $0.name == "type" && $0.value == "search" })
            let body = """
            [{"title":"Debian Netinst","size":654321,"seeders":9,"leechers":2,
              "downloadUrl":"http://127.0.0.1:9696/download/1",
              "infoUrl":"https://example.test/debian",
              "indexer":"ExampleIndexer",
              "categories":[{"name":"Linux"}]}]
            """
            return (200, Data(body.utf8))
        }
        let client = ExternalSearchClient(session: session)
        let results = try await client.search(
            configuration: ExternalSearchConfiguration(
                baseURL: "http://127.0.0.1:9696/",
                apiKey: "SENTINEL"
            ),
            query: "debian",
            category: "all"
        )
        XCTAssertEqual(results.count, 1)
        XCTAssertEqual(results.first?.fileName, "Debian Netinst")
        XCTAssertEqual(results.first?.seeders, 9)
        XCTAssertEqual(results.first?.engineName, "ExampleIndexer · Linux")
        XCTAssertTrue(results.first?.fileURL.contains("apikey=SENTINEL") == true)
    }

    func testIndexerCredentialsStayOnConfiguredOrigin() async throws {
        let origin = URL(string: "https://index.test")
        XCTAssertTrue(IndexerRedirectPolicy.matches(URL(string: "https://INDEX.test:443/path"), origin: origin))
        for url in ["https://other.test", "http://index.test", "https://index.test:8443", "https://user@index.test"] {
            XCTAssertFalse(IndexerRedirectPolicy.matches(URL(string: url), origin: origin))
        }
        StubURLProtocol.handler = { _ in
            let body = """
            [{"title":"A","downloadUrl":"http://127.0.0.1:9697/a"},
             {"title":"B","downloadUrl":"https://127.0.0.1:9696/b"},
             {"title":"C","downloadUrl":"http://127.0.0.1:9696/c?x=a%2Bb"}]
            """
            return (200, Data(body.utf8))
        }
        let rows = try await ExternalSearchClient(session: session).search(
            configuration: ExternalSearchConfiguration(baseURL: "http://127.0.0.1:9696/", apiKey: "fixture"),
            query: "linux", category: "all")
        XCTAssertEqual(Set(rows.map(\.fileURL)), ["http://127.0.0.1:9697/a", "https://127.0.0.1:9696/b",
            "http://127.0.0.1:9696/c?x=a%2Bb&apikey=fixture"])
    }

    func testProwlarrInventoryIncludesDisabledIndexersAndIgnoresProviderSettings() async throws {
        StubURLProtocol.handler = { request in
            XCTAssertEqual(request.url?.path, "/api/v1/indexer")
            XCTAssertNil(request.url?.query)
            XCTAssertEqual(request.value(forHTTPHeaderField: "X-Api-Key"), "fixture")
            let body = """
            [{"id":22,"name":"Offline tracker","enable":false,"fields":[{"name":"apiKey","value":"private"}]},
             {"id":3,"name":"Active tracker","enable":true}]
            """
            return (200, Data(body.utf8))
        }
        let indexers = try await ExternalSearchClient(session: session).installedIndexers(
            configuration: ExternalSearchConfiguration(baseURL: "http://localhost:9696", apiKey: "fixture"))
        XCTAssertEqual(indexers, [
            InstalledIndexer(id: 3, name: "Active tracker", enable: true),
            InstalledIndexer(id: 22, name: "Offline tracker", enable: false),
        ])
    }

    func testJackettInventoryRequestsConfiguredIndexersWithoutSearching() async throws {
        StubURLProtocol.handler = { request in
            XCTAssertEqual(request.url?.path, "/api/v2.0/indexers/all/results/torznab/api")
            let query = URLComponents(url: request.url!, resolvingAgainstBaseURL: false)?.queryItems
            XCTAssertEqual(query?.first(where: { $0.name == "configured" })?.value, "true")
            XCTAssertEqual(query?.first(where: { $0.name == "t" })?.value, "indexers")
            XCTAssertEqual(query?.first(where: { $0.name == "apikey" })?.value, "fixture")
            let body = """
            <indexers><indexer id="one" configured="true"><title>Tracker &amp; Feed</title></indexer></indexers>
            """
            return (200, Data(body.utf8))
        }
        let indexers = try await ExternalSearchClient(session: session).installedIndexers(
            configuration: ExternalSearchConfiguration(baseURL: "http://localhost:9117", apiKey: "fixture"))
        XCTAssertEqual(indexers.map(\.name), ["Tracker & Feed"])
    }

    func testSameMagnetFromMultipleJackettIndexersHasDistinctRows() async throws {
        StubURLProtocol.handler = { request in
            XCTAssertEqual(request.url?.path, "/api/v2.0/indexers/all/results")
            let body = """
            {"Results":[
              {"Title":"Image","MagnetUri":"magnet:?xt=urn:btih:0123456789abcdef0123456789abcdef01234567","Tracker":"First"},
              {"Title":"Image","MagnetUri":"magnet:?xt=urn:btih:0123456789abcdef0123456789abcdef01234567","Tracker":"Second"}
            ]}
            """
            return (200, Data(body.utf8))
        }
        let results = try await ExternalSearchClient(session: session).search(
            configuration: ExternalSearchConfiguration(baseURL: "http://localhost:9117", apiKey: "fixture"),
            query: "image",
            category: "all"
        )
        XCTAssertEqual(Set(results.map(\.engineName)), ["First", "Second"])
        XCTAssertEqual(Set(results.map(\.id)).count, 2)
    }

    @MainActor
    func testCredentialFailureKeepsSavedConnectionAndSuccessfulSaveSurvivesReload() throws {
        let suiteName = "DriftTests.search.\(UUID().uuidString)"
        let defaults = try XCTUnwrap(UserDefaults(suiteName: suiteName))
        defer { defaults.removePersistentDomain(forName: suiteName) }
        let existingURL = "http://localhost:9117"
        defaults.set(existingURL, forKey: "externalSearch.baseURL")

        var storedKey = "original"
        var canWrite = false
        let settings = ExternalSearchSettings(defaults: defaults, apiKey: storedKey) { key in
            guard canWrite else { return false }
            storedKey = key
            return true
        }
        XCTAssertThrowsError(try settings.save(baseURL: "http://localhost:9696", apiKey: "updated"))
        XCTAssertEqual(settings.configuration, ExternalSearchConfiguration(baseURL: existingURL, apiKey: "original"))
        XCTAssertEqual(defaults.string(forKey: "externalSearch.baseURL"), existingURL)

        canWrite = true
        try settings.save(baseURL: " http://localhost:9696/ ", apiKey: "updated")
        let restored = ExternalSearchSettings(defaults: defaults, apiKey: storedKey) { _ in false }
        XCTAssertEqual(restored.configuration, ExternalSearchConfiguration(baseURL: "http://localhost:9696", apiKey: "updated"))
    }

    func testHTTPErrorSurfaces() async throws {
        StubURLProtocol.handler = { _ in (500, Data()) }
        let client = ExternalSearchClient(session: session)
        do {
            _ = try await client.search(
                configuration: ExternalSearchConfiguration(
                    baseURL: "http://127.0.0.1:9117",
                    apiKey: "SENTINEL"
                ),
                query: "x",
                category: "all"
            )
            XCTFail("expected error")
        } catch ExternalSearchError.badStatus(500) {
            // expected
        }
    }

    func testAPIKeyRedaction() {
        let redacted = ExternalSearchClient.redactAPIKey(
            "http://127.0.0.1:9117/dl?apikey=SENTINEL&id=7"
        )
        XCTAssertFalse(redacted.contains("SENTINEL"))
        XCTAssertTrue(redacted.contains("REDACTED"))
        XCTAssertTrue(redacted.contains("id=7"))
    }

    func testPlusSignsAndDownloadURLPercentEncodingPreserved() async throws {
        StubURLProtocol.handler = { request in
            XCTAssertEqual(request.url?.path, "/api/v1/search")
            XCTAssertTrue(
                URLComponents(url: request.url!, resolvingAgainstBaseURL: false)?
                    .percentEncodedQuery?.contains("query=C%2B%2B%2020") == true
            )
            let body = """
            [{"title":"C++ Book","size":1024,"seeders":5,"leechers":1,
              "downloadUrl":"http://127.0.0.1:9696/download?file=C%2B%2B+Guide.torrent",
              "infoUrl":"https://example.test/cpp",
              "indexer":"ExampleIndexer"}]
            """
            return (200, Data(body.utf8))
        }
        let client = ExternalSearchClient(session: session)
        let results = try await client.search(
            configuration: ExternalSearchConfiguration(
                baseURL: "http://127.0.0.1:9696/",
                apiKey: "KEY+1"
            ),
            query: "C++ 20",
            category: "all"
        )
        XCTAssertEqual(results.count, 1)
        XCTAssertTrue(results[0].fileURL.contains("file=C%2B%2B+Guide.torrent"))
        XCTAssertTrue(results[0].fileURL.contains("apikey=KEY%2B1"))
    }

    func testBuiltInSearchWorksWithoutExternalProviderOrPlugins() async throws {
        StubURLProtocol.handler = { request in
            switch request.url?.host {
            case "apibay.org":
                let body = """
                [{"id":"101","name":"Ubuntu 26.04 Desktop","info_hash":"0123456789abcdef0123456789abcdef01234567","size":"4000000000","seeders":"42","leechers":"5"}]
                """
                return (200, Data(body.utf8))
            case "yts.mx":
                let body = """
                {"status":"ok","data":{"movies":[{"title_long":"Big Buck Bunny (2008)","url":"https://yts.mx/movies/bbb","torrents":[{"hash":"abcdef0123456789abcdef0123456789abcdef01","quality":"1080p","type":"web","seeds":15,"peers":2,"size_bytes":1234567}]}]}}
                """
                return (200, Data(body.utf8))
            default:
                return (503, Data())
            }
        }
        let results = try await BuiltInSearchClient(session: session).search(query: "ubuntu", category: "all")
        XCTAssertEqual(results.count, 2)
        XCTAssertEqual(results[0].fileName, "Ubuntu 26.04 Desktop")
        XCTAssertEqual(results[0].engineName, "The Pirate Bay")
        XCTAssertEqual(results[0].seeders, 42)
        XCTAssertTrue(results[0].fileURL.hasPrefix("magnet:?xt=urn:btih:0123456789abcdef0123456789abcdef01234567"))
        XCTAssertEqual(results[1].engineName, "YTS")
    }

    func testPythonPluginRunnerExecutesNovaPrinterPlugin() async throws {
        guard let python = PythonSearchRunner.findPythonExecutable() else {
            return
        }
        let dir = FileManager.default.temporaryDirectory.appendingPathComponent("drift-py-test-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: dir) }

        let script = """
        # VERSION: 2.1
        import novaprinter

        class sample_engine:
            url = 'https://example.test'
            name = 'SamplePy'

            def search(self, what, cat='all'):
                novaprinter.prettyPrinter({
                    'link': 'magnet:?xt=urn:btih:aaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaa&dn=' + what,
                    'name': f'{what} ISO',
                    'size': '2.5 GB',
                    'seeds': 33,
                    'leech': 4,
                    'engine_url': self.url,
                    'desc_link': 'https://example.test/item/1',
                })
        """
        let scriptURL = dir.appendingPathComponent("sample_engine.py")
        try Data(script.utf8).write(to: scriptURL)

        let results = try await PythonSearchRunner.run(
            scriptURL: scriptURL,
            pluginName: "SamplePy",
            query: "debian",
            category: "all",
            pythonOverride: python
        )
        XCTAssertEqual(results.count, 1)
        XCTAssertEqual(results[0].fileName, "debian ISO")
        XCTAssertEqual(results[0].seeders, 33)
        XCTAssertEqual(results[0].leechers, 4)
        XCTAssertEqual(results[0].engineName, "SamplePy")
        XCTAssertEqual(results[0].fileSize, Int64((2.5 * 1024 * 1024 * 1024).rounded()))
    }

    @MainActor
    func testPluginsManagerInstallsFromFileAndWebLinkAndPersists() async throws {
        let suiteName = "DriftTests.plugins.\(UUID().uuidString)"
        let defaults = try XCTUnwrap(UserDefaults(suiteName: suiteName))
        let pluginsDir = FileManager.default.temporaryDirectory.appendingPathComponent("drift-plugins-\(UUID().uuidString)")
        defer {
            defaults.removePersistentDomain(forName: suiteName)
            try? FileManager.default.removeItem(at: pluginsDir)
        }

        let manager = PluginsManager(defaults: defaults, session: session, pluginsDirectory: pluginsDir)
        XCTAssertTrue(manager.isBuiltInSearchEnabled)
        XCTAssertTrue(manager.hasAnySearchSource)

        let localPy = pluginsDir.appendingPathComponent("source_local.py")
        try FileManager.default.createDirectory(at: pluginsDir, withIntermediateDirectories: true)
        let pyBody = """
        # VERSION: 1.4
        import novaprinter
        class local_engine:
            url = 'https://local.example'
            name = 'Local Engine'
            def search(self, what, cat='all'):
                pass
        """
        try Data(pyBody.utf8).write(to: localPy)

        let installedLocal = try manager.installPlugin(fromFile: localPy)
        XCTAssertEqual(installedLocal.name, "Local Engine")
        XCTAssertEqual(installedLocal.version, "1.4")
        XCTAssertEqual(installedLocal.kind, .pythonSearch)
        XCTAssertEqual(manager.enabledPythonPlugins.count, 1)

        let badFile = pluginsDir.appendingPathComponent("notes.txt")
        try Data("hello".utf8).write(to: badFile)
        XCTAssertThrowsError(try manager.installPlugin(fromFile: badFile))

        StubURLProtocol.handler = { _ in
            let remotePy = """
            # VERSION: 3.0
            import novaprinter
            class web_engine:
                url = 'https://web.example'
                name = 'Web Engine'
                def search(self, what, cat='all'):
                    pass
            """
            return (200, Data(remotePy.utf8))
        }
        let installedWeb = try await manager.installPlugin(fromURL: "https://example.test/plugins/web_engine.py")
        XCTAssertEqual(installedWeb.name, "Web Engine")
        XCTAssertEqual(installedWeb.version, "3.0")
        XCTAssertEqual(installedWeb.sourceURL, "https://example.test/plugins/web_engine.py")

        let reloaded = PluginsManager(defaults: defaults, session: session, pluginsDirectory: pluginsDir)
        XCTAssertEqual(reloaded.enabledPythonPlugins.count, 2)

        reloaded.removePlugin(id: installedWeb.id)
        XCTAssertEqual(reloaded.enabledPythonPlugins.count, 1)
    }
}

/// URLSession stub for deterministic external-search tests.
final class StubURLProtocol: URLProtocol {
    nonisolated(unsafe) static var handler: ((URLRequest) throws -> (Int, Data))?

    override class func canInit(with request: URLRequest) -> Bool { true }

    override class func canonicalRequest(for request: URLRequest) -> URLRequest { request }

    override func startLoading() {
        guard let handler = Self.handler else {
            client?.urlProtocol(self, didFailWithError: URLError(.badServerResponse))
            return
        }
        do {
            let (status, data) = try handler(request)
            let response = HTTPURLResponse(
                url: request.url!,
                statusCode: status,
                httpVersion: "HTTP/1.1",
                headerFields: ["Content-Type": "application/json"]
            )!
            client?.urlProtocol(self, didReceive: response, cacheStoragePolicy: .notAllowed)
            client?.urlProtocol(self, didLoad: data)
            client?.urlProtocolDidFinishLoading(self)
        } catch {
            client?.urlProtocol(self, didFailWithError: error)
        }
    }

    override func stopLoading() {}
}
