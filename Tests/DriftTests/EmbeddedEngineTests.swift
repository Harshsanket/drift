import AVKit
import CryptoKit
import XCTest
@testable import Drift

final class EmbeddedEngineTests: XCTestCase {
    private var engine: EmbeddedEngine?
    private var stateDir: URL?

    override func tearDown() async throws {
        if let engine { await engine.stop() }
        if let stateDir { try? FileManager.default.removeItem(at: stateDir) }
        engine = nil
        stateDir = nil
        try await super.tearDown()
    }

    func testCheckpointFailurePreservesConnectionAndAllowsRetry() async throws {
        let root = URL(fileURLWithPath: FileManager.default.currentDirectoryPath)
        let binary = root.appendingPathComponent("engine/build/drift-engine")
        guard FileManager.default.isExecutableFile(atPath: binary.path) else {
            throw XCTSkip("Build drift-engine before running integration tests")
        }
        let dir = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        stateDir = dir
        let embedded = EmbeddedEngine(
            stateDir: dir,
            socketPath: "/tmp/drift-embedded-\(UUID().uuidString.prefix(8)).sock",
            binaryURL: binary
        )
        engine = embedded
        _ = try await embedded.start()
        let connection = try XCTUnwrap(embedded.currentConnection())
        let hash = String(repeating: "b", count: 40)
        _ = try await connection.request(EngineMessage(raw: [
            "op": "add", "magnet": "magnet:?xt=urn:btih:\(hash)", "options": ["stopped": true],
        ]))
        let resume = dir.appendingPathComponent("resume").path
        try FileManager.default.setAttributes([.posixPermissions: 0o500], ofItemAtPath: resume)
        defer { try? FileManager.default.setAttributes([.posixPermissions: 0o700], ofItemAtPath: resume) }
        do {
            try await embedded.checkpointBeforeQuit()
            XCTFail("Checkpoint must reject an unwritable resume directory")
        } catch EmbeddedEngineError.commandRejected {
            // An unsolicited diagnostic can arrive before the command reply.
            let reply = try await connection.request(EngineMessage(raw: ["op": "list"]))
            XCTAssertNotNil((reply.raw["torrents"] as? [String: Any])?[hash])
        }
        try FileManager.default.setAttributes([.posixPermissions: 0o700], ofItemAtPath: resume)
        try await embedded.checkpointBeforeQuit()
        let saved = await embedded.stop()
        XCTAssertTrue(saved)
    }

    func testStartsListsAndRemovesTorrent() async throws {
        let root = URL(fileURLWithPath: FileManager.default.currentDirectoryPath)
        let binary = root.appendingPathComponent("engine/build/drift-engine")
        guard FileManager.default.isExecutableFile(atPath: binary.path) else {
            throw XCTSkip("engine/build/drift-engine missing — run engine/build.sh first")
        }

        let dir = FileManager.default.temporaryDirectory
            .appendingPathComponent("drift-embedded-test-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        stateDir = dir

        // Unix-domain socket paths are limited to ~104 bytes; the XCTest
        // temporary directory is too deep for that.
        let socket = "/tmp/drift-embedded-\(UUID().uuidString.prefix(8)).sock"
        let embedded = EmbeddedEngine(
            stateDir: dir,
            socketPath: socket,
            binaryURL: binary
        )
        engine = embedded

        let version = try await embedded.start()
        XCTAssertEqual(version, "embedded")
        XCTAssertTrue(embedded.isConnected)
        XCTAssertEqual(embedded.loadTorrents().count, 0)

        let limits = SpeedSettings.Limits(downloadKiB: 1024, uploadKiB: 128)
        try await embedded.setGlobalLimits(limits)
        let appliedLimits = try await embedded.globalLimits()
        XCTAssertEqual(appliedLimits, limits)

        let connection = try XCTUnwrap(embedded.currentConnection())
        do {
            _ = try await connection.request(EngineMessage(raw: ["op": "add", "magnet": "invalid"]))
            XCTFail("An engine rejection must throw")
        } catch EmbeddedEngineError.commandRejected {
            let reply = try await connection.request(EngineMessage(raw: ["op": "list"]))
            XCTAssertEqual(reply.raw["op"] as? String, "list")
        }

        let hash = "0123456789abcdef0123456789abcdef01234567"
        let magnet = "magnet:?xt=urn:btih:\(hash)&dn=embedded-test"
        let placeholder = embedded.addTorrent(source: .magnetOrURL(magnet), options: AddOptions())
        XCTAssertEqual(placeholder.id, hash)

        let listed = try await waitUntil(timeout: 10) {
            embedded.loadTorrents().contains { $0.id == hash }
        }
        XCTAssertTrue(listed, "engine did not list the added magnet")
        let peers = try await embedded.fetchPeers(for: hash)
        XCTAssertTrue(peers.isEmpty)

        embedded.stop(ids: [hash])
        try await Task.sleep(nanoseconds: 200_000_000)
        embedded.start(ids: [hash])
        try await Task.sleep(nanoseconds: 200_000_000)

        embedded.remove(ids: [hash], deleteFiles: false)
        let removed = try await waitUntil(timeout: 10) {
            embedded.loadTorrents().isEmpty
        }
        XCTAssertTrue(removed, "engine did not remove the torrent")
    }


    func testParityFlagsOrganizersAndBans() async throws {
        let root = URL(fileURLWithPath: FileManager.default.currentDirectoryPath)
        let binary = root.appendingPathComponent("engine/build/drift-engine")
        guard FileManager.default.isExecutableFile(atPath: binary.path) else {
            throw XCTSkip("engine/build/drift-engine missing — run engine/build.sh first")
        }

        let dir = FileManager.default.temporaryDirectory
            .appendingPathComponent("drift-embedded-parity-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        stateDir = dir
        let socket = "/tmp/drift-embedded-\(UUID().uuidString.prefix(8)).sock"
        let embedded = EmbeddedEngine(
            stateDir: dir,
            socketPath: socket,
            binaryURL: binary
        )
        engine = embedded
        _ = try await embedded.start()

        let hash = "89abcdef0123456789abcdef0123456789abcdef"
        embedded.addTorrent(
            source: .magnetOrURL("magnet:?xt=urn:btih:\(hash)&dn=parity-test"),
            options: AddOptions()
        )
        let listed = try await waitUntil(timeout: 10) {
            embedded.loadTorrents().contains { $0.id == hash }
        }
        XCTAssertTrue(listed)

        embedded.createCategory(name: "DriftParity", savePath: "/tmp/drift-parity")
        embedded.createTags(["alpha", "beta"])
        embedded.setCategory(ids: [hash], category: "DriftParity")
        embedded.addTags(ids: [hash], tags: ["alpha"])

        let organized = try await waitUntil(timeout: 10) {
            guard let summary = embedded.loadTorrents().first(where: { $0.id == hash }) else { return false }
            return summary.category == "DriftParity" && summary.tags.contains("alpha")
        }
        XCTAssertTrue(organized, "category/tags did not reach the summary")
        let organizersLoaded = try await waitUntil(timeout: 5) {
            embedded.categories().contains { $0.name == "DriftParity" }
                && embedded.tags().contains("alpha")
        }
        XCTAssertTrue(
            organizersLoaded,
            "categories=\(embedded.categories().map(\.name)) tags=\(embedded.tags())"
        )

        embedded.toggleSequentialDownload(ids: [hash])
        embedded.setSuperSeeding(ids: [hash], enabled: true)
        embedded.setSeedPolicy(.double, ids: [hash])
        embedded.setAutoManagement(ids: [hash], enabled: false)
        embedded.toggleFirstLastPiecePriority(ids: [hash])
        let flags = try await waitUntil(timeout: 10) {
            guard let summary = embedded.loadTorrents().first(where: { $0.id == hash }) else { return false }
            return summary.sequential
                && summary.superSeeding
                && summary.seedPolicy == 200
                && !summary.autoManaged
                && summary.firstLastPiecePriority
        }
        XCTAssertTrue(flags, "engine flags did not round-trip")

        await embedded.banIPs(["203.0.113.9"])
        let banApplied = try await waitUntil(timeout: 5) {
            await embedded.bannedIPs().contains("203.0.113.9")
        }
        XCTAssertTrue(banApplied)
        await embedded.unbanIPs(["203.0.113.9"])
        let banCleared = try await waitUntil(timeout: 5) {
            await !embedded.bannedIPs().contains("203.0.113.9")
        }
        XCTAssertTrue(banCleared)

        embedded.removeCategories(names: ["DriftParity"])
        embedded.deleteTags(["alpha", "beta"])
        let cleared = try await waitUntil(timeout: 10) {
            guard let summary = embedded.loadTorrents().first(where: { $0.id == hash }) else { return false }
            return summary.category == nil && summary.tags.isEmpty
        }
        XCTAssertTrue(cleared, "organizers did not clear")

        embedded.remove(ids: [hash], deleteFiles: false)
        let removed = try await waitUntil(timeout: 10) {
            embedded.loadTorrents().isEmpty
        }
        XCTAssertTrue(removed)
    }


    func testOrganizersAndBansSurviveRestart() async throws {
        let root = URL(fileURLWithPath: FileManager.default.currentDirectoryPath)
        let binary = root.appendingPathComponent("engine/build/drift-engine")
        guard FileManager.default.isExecutableFile(atPath: binary.path) else {
            throw XCTSkip("engine/build/drift-engine missing — run engine/build.sh first")
        }

        let dir = FileManager.default.temporaryDirectory
            .appendingPathComponent("drift-embedded-restart-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        stateDir = dir
        let socket = "/tmp/drift-embedded-\(UUID().uuidString.prefix(8)).sock"
        let hash = "fedcba9876543210fedcba9876543210fedcba98"

        var embedded = EmbeddedEngine(stateDir: dir, socketPath: socket, binaryURL: binary)
        engine = embedded
        _ = try await embedded.start()
        embedded.addTorrent(
            source: .magnetOrURL("magnet:?xt=urn:btih:\(hash)&dn=restart-test"),
            options: AddOptions()
        )
        _ = try await waitUntil(timeout: 10) { embedded.loadTorrents().contains { $0.id == hash } }

        embedded.createCategory(name: "Persisted", savePath: "/tmp/persisted")
        embedded.createTags(["keep-me"])
        embedded.setCategory(ids: [hash], category: "Persisted")
        embedded.addTags(ids: [hash], tags: ["keep-me"])
        await embedded.banIPs(["198.51.100.7"])
        _ = try await waitUntil(timeout: 10) {
            guard let summary = embedded.loadTorrents().first(where: { $0.id == hash }) else { return false }
            return summary.category == "Persisted" && summary.tags.contains("keep-me")
        }

        embedded.setSeedPolicy(.double, ids: [hash])
        let policySet = try await waitUntil(timeout: 5) {
            embedded.loadTorrents().first { $0.id == hash }?.seedPolicy == 200
        }
        XCTAssertTrue(policySet)
        await embedded.stop()
        embedded = EmbeddedEngine(stateDir: dir, socketPath: socket, binaryURL: binary)
        engine = embedded
        _ = try await embedded.start()
        // Ready means the initial list and its organizers have both arrived.
        let restored = try XCTUnwrap(embedded.loadTorrents().first { $0.id == hash })
        XCTAssertEqual(restored.seedPolicy, 200)
        XCTAssertEqual(restored.category, "Persisted")
        XCTAssertTrue(restored.tags.contains("keep-me"))
        XCTAssertTrue(embedded.categories().contains { $0.name == "Persisted" })
        let bans = await embedded.bannedIPs()
        XCTAssertTrue(bans.contains("198.51.100.7"), "ban list did not survive restart")

        embedded.remove(ids: [hash], deleteFiles: false)
        _ = try await waitUntil(timeout: 10) { embedded.loadTorrents().isEmpty }
    }


    func testBackup331() async throws {
        let root = URL(fileURLWithPath: FileManager.default.currentDirectoryPath)
        let binary = root.appendingPathComponent("engine/build/drift-engine")
        guard FileManager.default.isExecutableFile(atPath: binary.path) else {
            throw XCTSkip("engine/build/drift-engine missing — run engine/build.sh first")
        }

        let dir = FileManager.default.temporaryDirectory
            .appendingPathComponent("drift-embedded-file-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        stateDir = dir
        let socket = "/tmp/drift-embedded-\(UUID().uuidString.prefix(8)).sock"
        let embedded = EmbeddedEngine(stateDir: dir, socketPath: socket, binaryURL: binary)
        engine = embedded
        _ = try await embedded.start()

        // Single-file fixture with one tracker and one url-list web seed.
        let torrentBase64 = "ZDg6YW5ub3VuY2UyNzpodHRwOi8vMTI3LjAuMC4xOjEvYW5ub3VuY2U0OmluZm9kNjpsZW5ndGhpMTAyNGU0Om5hbWU4OnRlc3QuYmluMTI6cGllY2UgbGVuZ3RoaTE2Mzg0ZTY6cGllY2VzMjA6AAAAAAAAAAAAAAAAAAAAAAAAAABlODp1cmwtbGlzdDIzOmh0dHA6Ly8xMjcuMC4wLjE6MS9maWxlZQ=="
        let torrentData = try XCTUnwrap(Data(base64Encoded: torrentBase64))
        let torrentURL = dir.appendingPathComponent("fixture.torrent")
        try torrentData.write(to: torrentURL)

        embedded.addTorrent(source: .torrentFile(torrentURL), options: AddOptions())
        let listed = try await waitUntil(timeout: 10) {
            embedded.loadTorrents().contains { $0.id.count == 40 }
        }
        XCTAssertTrue(listed)
        let hash = try XCTUnwrap(embedded.loadTorrents().first { $0.id.count == 40 }?.id)

        let items = try await embedded.snapshot(embedded.loadTorrents())
        let item = try XCTUnwrap(items.first)
        try LibraryArchive(items:items).validate()
        do {
            try await embedded.restore(item,destination:dir.path)
            XCTFail("duplicate accepted")
        } catch {}
        embedded.remove(ids:[hash],deleteFiles:false)
        let removed = try await waitUntil(timeout:8) { embedded.loadTorrents().isEmpty }
        XCTAssertTrue(removed)
        let versions = await embedded.vault.versions()
        let file = try XCTUnwrap(versions.first)
        let archive = try await embedded.vault.read(file)
        try await embedded.restore(archive.items[0],destination:dir.path)
        let paused = try await waitUntil(timeout:8) { embedded.loadTorrents().first?.status == .stopped }
        XCTAssertTrue(paused)
        let details = await embedded.fetchDetails(for:hash)
        XCTAssertTrue(details.trackers.contains { $0.url.contains("127.0.0.1:1/announce") })
        XCTAssertTrue(details.webSeeds.contains { $0.url.contains("127.0.0.1:1/file") })
    }

    func testTorrentFileDetailsTrackersWebSeedsAndPriorities() async throws {
        let root = URL(fileURLWithPath: FileManager.default.currentDirectoryPath)
        let binary = root.appendingPathComponent("engine/build/drift-engine")
        guard FileManager.default.isExecutableFile(atPath: binary.path) else {
            throw XCTSkip("engine/build/drift-engine missing — run engine/build.sh first")
        }

        let dir = FileManager.default.temporaryDirectory
            .appendingPathComponent("drift-embedded-file-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        stateDir = dir
        let socket = "/tmp/drift-embedded-\(UUID().uuidString.prefix(8)).sock"
        let embedded = EmbeddedEngine(stateDir: dir, socketPath: socket, binaryURL: binary)
        engine = embedded
        _ = try await embedded.start()

        // Single-file fixture with one tracker and one url-list web seed.
        let torrentBase64 = "ZDg6YW5ub3VuY2UyNzpodHRwOi8vMTI3LjAuMC4xOjEvYW5ub3VuY2U0OmluZm9kNjpsZW5ndGhpMTAyNGU0Om5hbWU4OnRlc3QuYmluMTI6cGllY2UgbGVuZ3RoaTE2Mzg0ZTY6cGllY2VzMjA6AAAAAAAAAAAAAAAAAAAAAAAAAABlODp1cmwtbGlzdDIzOmh0dHA6Ly8xMjcuMC4wLjE6MS9maWxlZQ=="
        let torrentData = try XCTUnwrap(Data(base64Encoded: torrentBase64))
        let torrentURL = dir.appendingPathComponent("fixture.torrent")
        try torrentData.write(to: torrentURL)

        embedded.addTorrent(source: .torrentFile(torrentURL), options: AddOptions())
        let listed = try await waitUntil(timeout: 10) {
            embedded.loadTorrents().contains { $0.id.count == 40 }
        }
        XCTAssertTrue(listed)
        let hash = try XCTUnwrap(embedded.loadTorrents().first { $0.id.count == 40 }?.id)

        var details = await embedded.fetchDetails(for: hash)
        for _ in 0..<50 where details.files.isEmpty {
            try await Task.sleep(nanoseconds: 100_000_000)
            details = await embedded.fetchDetails(for: hash)
        }
        XCTAssertEqual(details.files.count, 1)
        XCTAssertEqual(details.files.first?.name, "test.bin")
        XCTAssertTrue(details.trackers.contains { $0.url.contains("127.0.0.1:1/announce") })
        XCTAssertTrue(details.webSeeds.contains { $0.url.contains("127.0.0.1:1/file") })

        let exported = try await embedded.torrentExportData(id: hash)
        let meta = try TorrentMeta.decode(exported)
        XCTAssertEqual(meta.pieceCount, 1)
        XCTAssertEqual(meta.totalLength, 1024)
        let states = try await embedded.pieceStates(id: hash)
        XCTAssertEqual(states.count, 1)

        embedded.setFilePriority(id: hash, fileIndex: 0, priority: .maximum)
        let priorityApplied = try await waitUntil(timeout: 10) {
            await embedded.fetchDetails(for: hash).files.first?.priority == .maximum
        }
        XCTAssertTrue(priorityApplied)

        embedded.recheck(ids: [hash])
        embedded.forceStart(ids: [hash])
        embedded.queue(ids: [hash], move: .top)
        embedded.setLocation(ids: [hash], location: dir.path)

        embedded.addTrackers(id: hash, urls: ["http://127.0.0.1:2/announce"])
        let trackerAdded = try await waitUntil(timeout: 10) {
            await embedded.fetchDetails(for: hash).trackers.contains { $0.url.contains("127.0.0.1:2/announce") }
        }
        XCTAssertTrue(trackerAdded)
        embedded.editTracker(
            id: hash,
            oldURL: "http://127.0.0.1:2/announce",
            newURL: "http://127.0.0.1:3/announce"
        )
        let trackerEdited = try await waitUntil(timeout: 10) {
            await embedded.fetchDetails(for: hash).trackers.contains { $0.url.contains("127.0.0.1:3/announce") }
        }
        XCTAssertTrue(trackerEdited)
        embedded.removeTrackers(id: hash, urls: ["http://127.0.0.1:3/announce"])
        let trackerRemoved = try await waitUntil(timeout: 10) {
            await !embedded.fetchDetails(for: hash).trackers.contains { $0.url.contains("127.0.0.1:3/announce") }
        }
        XCTAssertTrue(trackerRemoved)

        embedded.addWebSeeds(id: hash, urls: ["http://127.0.0.1:4/file"])
        let seedAdded = try await waitUntil(timeout: 10) {
            await embedded.fetchDetails(for: hash).webSeeds.contains { $0.url.contains("127.0.0.1:4/file") }
        }
        XCTAssertTrue(seedAdded)
        embedded.editWebSeed(
            id: hash,
            oldURL: "http://127.0.0.1:4/file",
            newURL: "http://127.0.0.1:5/file"
        )
        let seedEdited = try await waitUntil(timeout: 10) {
            await embedded.fetchDetails(for: hash).webSeeds.contains { $0.url.contains("127.0.0.1:5/file") }
        }
        XCTAssertTrue(seedEdited)
        embedded.removeWebSeeds(id: hash, urls: ["http://127.0.0.1:5/file"])
        let seedRemoved = try await waitUntil(timeout: 10) {
            await !embedded.fetchDetails(for: hash).webSeeds.contains { $0.url.contains("127.0.0.1:5/file") }
        }
        XCTAssertTrue(seedRemoved)

        embedded.rename(id: hash, name: "renamed.bin")
        let renamed = try await waitUntil(timeout: 10) {
            embedded.loadTorrents().first { $0.id == hash }?.name == "renamed.bin"
        }
        XCTAssertTrue(renamed)

        embedded.remove(ids: [hash], deleteFiles: false)
        _ = try await waitUntil(timeout: 10) { embedded.loadTorrents().isEmpty }
    }


    func testExternalSearchResultsFeedAdd() async throws {
        let root = URL(fileURLWithPath: FileManager.default.currentDirectoryPath)
        let binary = root.appendingPathComponent("engine/build/drift-engine")
        guard FileManager.default.isExecutableFile(atPath: binary.path) else {
            throw XCTSkip("engine/build/drift-engine missing — run engine/build.sh first")
        }
        let dir = FileManager.default.temporaryDirectory
            .appendingPathComponent("drift-embedded-search-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        stateDir = dir
        let socket = "/tmp/drift-embedded-\(UUID().uuidString.prefix(8)).sock"

        let configuration = URLSessionConfiguration.ephemeral
        configuration.protocolClasses = [StubURLProtocol.self]
        let session = URLSession(configuration: configuration)
        let hash = "cafebabe0123456789abcdef0123456789abcdef"
        StubURLProtocol.handler = { request in
            guard request.url?.path.contains("results") == true else { return (404, Data()) }
            let body = """
            {"Results":[{"Title":"Search Fixture","MagnetUri":"magnet:?xt=urn:btih:\(hash)","Size":42,"Seeders":7,"Peers":1,"Tracker":"Fixture"}]}
            """
            return (200, Data(body.utf8))
        }
        defer { StubURLProtocol.handler = nil }

        let embedded = EmbeddedEngine(
            stateDir: dir,
            socketPath: socket,
            binaryURL: binary,
            searchConfiguration: ExternalSearchConfiguration(
                baseURL: "http://127.0.0.1:9117",
                apiKey: "K"
            ),
            urlSession: session
        )
        engine = embedded
        _ = try await embedded.start()

        let searchID = await embedded.startSearch(pattern: "fixture", category: "all")
        let id = try XCTUnwrap(searchID)
        let finished = try await waitUntil(timeout: 10) {
            await embedded.searchResults(id: id)?.status == "Stopped"
        }
        XCTAssertTrue(finished)
        let searchResponse = await embedded.searchResults(id: id)
        let response = try XCTUnwrap(searchResponse)
        XCTAssertEqual(response.results.count, 1)
        let result = try XCTUnwrap(response.results.first)
        XCTAssertEqual(result.fileName, "Search Fixture")
        XCTAssertEqual(result.seeders, 7)

        embedded.addTorrent(source: .magnetOrURL(result.fileURL), options: AddOptions())
        let added = try await waitUntil(timeout: 10) {
            embedded.loadTorrents().contains { $0.id == hash }
        }
        XCTAssertTrue(added)
        embedded.remove(ids: [hash], deleteFiles: false)
        _ = try await waitUntil(timeout: 10) { embedded.loadTorrents().isEmpty }
    }

    func testTorrentURLAddFetchesBytes() async throws {
        let root = URL(fileURLWithPath: FileManager.default.currentDirectoryPath)
        let binary = root.appendingPathComponent("engine/build/drift-engine")
        guard FileManager.default.isExecutableFile(atPath: binary.path) else {
            throw XCTSkip("engine/build/drift-engine missing — run engine/build.sh first")
        }
        let dir = FileManager.default.temporaryDirectory
            .appendingPathComponent("drift-embedded-url-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        stateDir = dir
        let socket = "/tmp/drift-embedded-\(UUID().uuidString.prefix(8)).sock"

        let fixture = "ZDg6YW5ub3VuY2UyNzpodHRwOi8vMTI3LjAuMC4xOjEvYW5ub3VuY2U0OmluZm9kNjpsZW5ndGhpMTAyNGU0Om5hbWU4OnRlc3QuYmluMTI6cGllY2UgbGVuZ3RoaTE2Mzg0ZTY6cGllY2VzMjA6AAAAAAAAAAAAAAAAAAAAAAAAAABlODp1cmwtbGlzdDIzOmh0dHA6Ly8xMjcuMC4wLjE6MS9maWxlZQ=="
        let fixtureData = try XCTUnwrap(Data(base64Encoded: fixture))
        let configuration = URLSessionConfiguration.ephemeral
        configuration.protocolClasses = [StubURLProtocol.self]
        let session = URLSession(configuration: configuration)
        StubURLProtocol.handler = { _ in (200, fixtureData) }
        defer { StubURLProtocol.handler = nil }

        let embedded = EmbeddedEngine(
            stateDir: dir,
            socketPath: socket,
            binaryURL: binary,
            urlSession: session
        )
        engine = embedded
        _ = try await embedded.start()
        embedded.addTorrent(
            source: .magnetOrURL("http://127.0.0.1:9117/fixture.torrent"),
            options: AddOptions()
        )
        let added = try await waitUntil(timeout: 10) {
            embedded.loadTorrents().contains { $0.id.count == 40 }
        }
        XCTAssertTrue(added)
        let hash = try XCTUnwrap(embedded.loadTorrents().first { $0.id.count == 40 }?.id)
        XCTAssertEqual(embedded.loadTorrents().first { $0.id == hash }?.name, "test.bin")
        embedded.remove(ids: [hash], deleteFiles: false)
        _ = try await waitUntil(timeout: 10) { embedded.loadTorrents().isEmpty }
    }

    func testStopsReadingOversizedTorrentMetadata() async throws {
        let directory = FileManager.default.temporaryDirectory
            .appendingPathComponent("drift-metadata-limit-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        stateDir = directory
        let localFile = directory.appendingPathComponent("too-large.torrent")
        FileManager.default.createFile(atPath: localFile.path, contents: nil)
        let handle = try FileHandle(forWritingTo: localFile)
        try handle.truncate(atOffset: UInt64(MetadataLimitURLProtocol.overLimit))
        try handle.close()

        let configuration = URLSessionConfiguration.ephemeral
        configuration.protocolClasses = [MetadataLimitURLProtocol.self]
        let session = URLSession(configuration: configuration)
        defer { session.invalidateAndCancel() }
        let embedded = EmbeddedEngine(stateDir: directory, urlSession: session)
        let sources: [AddSource] = [
            .torrentFile(localFile),
            .magnetOrURL("https://metadata-fixture.invalid/declared.torrent"),
            .magnetOrURL("https://metadata-fixture.invalid/streamed.torrent"),
        ]
        for source in sources {
            let rejected = expectation(description: "Oversized metadata rejected")
            embedded.onCommandError = { message in
                XCTAssertEqual(message, EmbeddedEngineError.metadataTooLarge.localizedDescription)
                rejected.fulfill()
            }
            _ = embedded.addTorrent(source: source, options: AddOptions())
            await fulfillment(of: [rejected], timeout: 15)
            XCTAssertTrue(embedded.loadTorrents().isEmpty)
        }
    }


    func testImportsQBittorrentBackup() async throws {
        let root = URL(fileURLWithPath: FileManager.default.currentDirectoryPath)
        let binary = root.appendingPathComponent("engine/build/drift-engine")
        guard FileManager.default.isExecutableFile(atPath: binary.path) else {
            throw XCTSkip("engine/build/drift-engine missing — run engine/build.sh first")
        }
        let dir = FileManager.default.temporaryDirectory
            .appendingPathComponent("drift-embedded-import-\(UUID().uuidString)", isDirectory: true)
        let downloadDir = dir.appendingPathComponent("downloads", isDirectory: true)
        let backup = dir.appending(path: "qBittorrent/BT_backup", directoryHint: .isDirectory)
        try FileManager.default.createDirectory(at: downloadDir, withIntermediateDirectories: true)
        try FileManager.default.createDirectory(at: backup, withIntermediateDirectories: true)
        stateDir = dir

        XCTAssertNil(QBitBackup.locate(in: [dir]))
        let plainHash = try writeImportTorrent(named: "plain.bin", in: backup, withResume: false)
        let resumeHash = try writeImportTorrent(named: "resume.bin", in: backup, withResume: true)
        let expected = Set([plainHash, resumeHash])
        let detectedBackup = try XCTUnwrap(QBitBackup.locate(in: [dir]))
        XCTAssertEqual(detectedBackup.path, backup.path)

        let socket = "/tmp/drift-embedded-\(UUID().uuidString.prefix(8)).sock"
        let embedded = EmbeddedEngine(stateDir: dir, socketPath: socket, binaryURL: binary)
        engine = embedded
        _ = try await embedded.start()

        let result = await embedded.importQbittorrent(
            backupPath: detectedBackup.path,
            savePath: downloadDir.path,
            start: false
        )
        XCTAssertEqual(result.imported, 2)
        XCTAssertEqual(result.skipped, 0)
        XCTAssertTrue(result.errors.isEmpty, "\(result.errors)")
        let imported = try await waitUntil(timeout: 10) {
            Set(embedded.loadTorrents().map(\.id)) == expected
        }
        XCTAssertTrue(imported)
        for torrent in embedded.loadTorrents() {
            XCTAssertEqual(torrent.savePath, downloadDir.path)
            XCTAssertEqual(torrent.status, .stopped)
            XCTAssertFalse(torrent.autoManaged)
        }
        let resumed = try XCTUnwrap(embedded.loadTorrents().first { $0.id == resumeHash })
        XCTAssertEqual(resumed.name, "Imported")
        XCTAssertEqual(resumed.category, "Imported")
        XCTAssertEqual(resumed.tags, ["fixture"])

        let duplicate = await embedded.importQbittorrent(backupPath: backup.path, savePath: downloadDir.path)
        XCTAssertEqual(duplicate.imported, 0)
        XCTAssertEqual(duplicate.skipped, 2)
        XCTAssertTrue(duplicate.errors.isEmpty, "\(duplicate.errors)")
    }

    private func writeImportTorrent(named name: String, in directory: URL, withResume: Bool) throws -> String {
        let pieceHash = Insecure.SHA1.hash(data: Data(repeating: 0, count: 1024))
        var info = Data("d6:lengthi1024e4:name\(name.utf8.count):\(name)12:piece lengthi16384e6:pieces20:".utf8)
        info.append(contentsOf: pieceHash)
        info.append(contentsOf: "e".utf8)
        let infoHash = Insecure.SHA1.hash(data: info)
        let hash = infoHash.map { String(format: "%02x", $0) }.joined()
        var torrent = Data("d4:info".utf8)
        torrent.append(info)
        torrent.append(contentsOf: "e".utf8)
        try torrent.write(to: directory.appendingPathComponent("\(hash).torrent"))

        if withResume {
            var resume = Data("d12:auto_managedi1e11:file-format22:libtorrent resume file12:file-versioni1e9:info-hash20:".utf8)
            resume.append(contentsOf: infoHash)
            resume.append(contentsOf: "6:pausedi0e12:qBt-category8:Imported8:qBt-name8:Imported8:qBt-tagsl7:fixtureee".utf8)
            try resume.write(to: directory.appendingPathComponent("\(hash).fastresume"))
        }
        return hash
    }

    func testFailedStartDoesNotBlockRetry() async throws {
        let root = URL(fileURLWithPath: FileManager.default.currentDirectoryPath)
        let binary = root.appendingPathComponent("engine/build/drift-engine")
        guard FileManager.default.isExecutableFile(atPath: binary.path) else {
            throw XCTSkip("engine/build/drift-engine missing — run engine/build.sh first")
        }

        let dir = FileManager.default.temporaryDirectory
            .appendingPathComponent("drift-embedded-retry-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        stateDir = dir
        let socket = "/tmp/drift-embedded-\(UUID().uuidString.prefix(8)).sock"
        let missing = dir.appendingPathComponent("missing-drift-engine")
        let embedded = EmbeddedEngine(stateDir: dir, socketPath: socket, binaryURL: missing)
        engine = embedded

        do {
            _ = try await embedded.start()
            XCTFail("start() should fail while the engine binary is missing")
        } catch {
            // Expected: the first attempt records a failure.
        }

        // Installing the engine at the same path must let a retry succeed;
        // start() must not rethrow the cached first error.
        try FileManager.default.createSymbolicLink(at: missing, withDestinationURL: binary)
        let version = try await embedded.start()
        XCTAssertEqual(version, "embedded")
        XCTAssertTrue(embedded.isConnected)
    }

    @MainActor
    func testBoostWritesThroughLibtorrentAndPreservesStoppedState() async throws {
        let binary = URL(fileURLWithPath: FileManager.default.currentDirectoryPath)
            .appendingPathComponent("engine/build/drift-engine")
        guard FileManager.default.isExecutableFile(atPath: binary.path) else {
            throw XCTSkip("engine/build/drift-engine missing — run engine/build.sh first")
        }

        let dir = FileManager.default.temporaryDirectory
            .appendingPathComponent("drift-boost-\(UUID().uuidString)", isDirectory: true)
        let download = dir.appendingPathComponent("downloads", isDirectory: true)
        try FileManager.default.createDirectory(at: download, withIntermediateDirectories: true)
        stateDir = dir
        let socket = "/tmp/drift-boost-\(UUID().uuidString.prefix(8)).sock"
        let embedded = EmbeddedEngine(stateDir: dir, socketPath: socket, binaryURL: binary)
        engine = embedded
        _ = try await embedded.start()

        let payload = BoostFixtureURLProtocol.payload
        let firstSize = BoostFixtureURLProtocol.firstSize
        let secondSize = payload.count - firstSize
        let pieceLength = 16_384
        let files = "ld6:lengthi\(firstSize)e4:pathl5:a.bineed6:lengthi\(secondSize)e4:pathl5:b.bineee"
        var info = Data("d5:files\(files)4:name5:boost12:piece lengthi\(pieceLength)e6:pieces40:".utf8)
        info.append(contentsOf: Insecure.SHA1.hash(data: payload.prefix(pieceLength)))
        info.append(contentsOf: Insecure.SHA1.hash(data: payload.dropFirst(pieceLength)))
        info.append(UInt8(ascii: "e"))
        let hash = Insecure.SHA1.hash(data: info).map { String(format: "%02x", $0) }.joined()
        let torrent = dir.appendingPathComponent("boost.torrent")
        try (Data("d4:info".utf8) + info + Data("e".utf8)).write(to: torrent)
        let decoy = Data(repeating: 9, count: firstSize)
        let decoyPath = download.appendingPathComponent("a.bin")
        try decoy.write(to: decoyPath)
        embedded.addTorrent(
            source: .torrentFile(torrent), options: AddOptions(savePath: download.path, startAutomatically: false)
        )

        let deadline = ContinuousClock.now + .seconds(6)
        while (try? await embedded.hasBoostPiece(id: hash, piece: 0)) == nil,
              ContinuousClock.now < deadline {
            try await Task.sleep(for: .milliseconds(25))
        }
        let initial = try await embedded.pieceStates(id: hash)
        XCTAssertEqual(initial, [0, 0])
        let missing = try await embedded.mediaRange(id: hash, index: 0, token: "test", offset: 0)
        XCTAssertEqual(missing.available, 0)
        await embedded.endPlayback("test")
        let mirror = "https://boost-fixture.example/mirror/"
        let cancelled = TorrentBoostTask(engine: embedded, hash: hash, torrentName: "boost", extraMirror: mirror) {
            XCTFail("A pre-cancelled boost must not create an HTTP session")
            return URLSession(configuration: .ephemeral)
        }
        cancelled.start()
        cancelled.cancel()
        try await waitForBoost(cancelled)
        XCTAssertEqual(cancelled.status, .failed)
        XCTAssertEqual(cancelled.boostedPieces, 0)
        XCTAssertEqual(embedded.loadTorrents().first { $0.id == hash }?.status, .stopped)

        let task = TorrentBoostTask(engine: embedded, hash: hash, torrentName: "boost", extraMirror: mirror) {
            let configuration = URLSessionConfiguration.ephemeral
            configuration.protocolClasses = [BoostFixtureURLProtocol.self]
            return URLSession(configuration: configuration)
        }
        task.start()
        try await waitForBoost(task)
        XCTAssertEqual(task.status, .done, task.message)
        XCTAssertEqual(task.boostedPieces, 2)
        XCTAssertEqual(task.boostedBytes, Int64(payload.count))
        let complete = try await embedded.pieceStates(id: hash)
        XCTAssertEqual(complete, [1, 1])
        let tail = try await embedded.mediaRange(id: hash, index: 1, token: "test", offset: 1)
        XCTAssertEqual(tail.available, secondSize - 1)
        let bytes = try await tail.read(at: 1, count: tail.available)
        XCTAssertEqual(bytes, payload.dropFirst(firstSize + 1))
        await embedded.endPlayback("test")
        let torrentDirectory = download.appendingPathComponent("boost", isDirectory: true)
        XCTAssertEqual(try Data(contentsOf: torrentDirectory.appendingPathComponent("a.bin")), payload.prefix(firstSize))
        XCTAssertEqual(try Data(contentsOf: torrentDirectory.appendingPathComponent("b.bin")), payload.dropFirst(firstSize))
        XCTAssertEqual(try Data(contentsOf: decoyPath), decoy)
        XCTAssertEqual(embedded.loadTorrents().first { $0.id == hash }?.status, .stopped)
    }

    @MainActor
    private func waitForBoost(_ task: TorrentBoostTask) async throws {
        let deadline = ContinuousClock.now + .seconds(20)
        while task.status == .planning || task.status == .boosting {
            guard ContinuousClock.now < deadline else {
                task.cancel()
                XCTFail("The boost did not terminate")
                return
            }
            try await Task.sleep(for: .milliseconds(25))
        }
    }

    @MainActor func testMediaFormats330() async throws {
        guard let folder = ProcessInfo.processInfo.environment["DRIFT_TEST_FORMATS"] else {
            throw XCTSkip("Set DRIFT_TEST_FORMATS to the generated media fixture directory")
        }
        let dir = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        stateDir = dir
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        let binary = URL(fileURLWithPath: #filePath).deletingLastPathComponent().deletingLastPathComponent()
            .deletingLastPathComponent().appendingPathComponent("engine/build/drift-engine")
        let embedded = EmbeddedEngine(stateDir: dir, socketPath: "/tmp/formats-\(UUID()).sock", binaryURL: binary)
        engine = embedded
        _ = try await embedded.start()
        for name in ["broken.mp4","clip.mov","clip.m4v","clip.m4a","clip.mp3","clip.wav","clip.aac"] {
            let payload = try Data(contentsOf: URL(fileURLWithPath: folder).appendingPathComponent(name))
            var pieces = Data()
            for start in stride(from: 0, to: payload.count, by: 16384) {
                pieces.append(contentsOf: Insecure.SHA1.hash(data: payload[start..<min(start + 16384, payload.count)]))
            }
            var info = Data("d6:lengthi\(payload.count)e4:name\(name.utf8.count):\(name)12:piece lengthi16384e6:pieces\(pieces.count):".utf8)
            info.append(pieces)
            info.append(Data("7:privatei1ee".utf8))
            let hash = Insecure.SHA1.hash(data: info).map { String(format: "%02x", $0) }.joined()
            let torrent = dir.appendingPathComponent(name + ".torrent")
            try (Data("d4:info".utf8) + info + Data("e".utf8)).write(to: torrent)
            try payload.write(to: dir.appendingPathComponent(name))
            _ = embedded.addTorrent(source: .torrentFile(torrent), options: AddOptions(savePath: dir.path))
            var ready = false
            for _ in 0..<100 {
                ready = (try? await embedded.hasBoostPiece(id: hash, piece: 0)) == true
                if ready { break }
                try await Task.sleep(for: .milliseconds(100))
            }
            XCTAssertTrue(ready, name)
            let row = FileRow(name: name, size: Int64(payload.count), progress: 1, priority: .normal)
            let source = MediaLoader(id: hash, index: 0, file: row, engine: embedded)
            defer { source.stop() }
            let asset = MediaPlayer.asset(for: name)
            asset.resourceLoader.setDelegate(source, queue: .main)
            if name == "broken.mp4" {
                let playable = try? await asset.load(.isPlayable)
                XCTAssertNotEqual(playable, true)
                continue
            }
            let player = AVPlayer(playerItem: AVPlayerItem(asset: asset))
            player.isMuted = true
            player.play()
            for _ in 0..<100 where player.currentTime().seconds < 0.2 && player.currentItem?.status != .failed {
                try await Task.sleep(for: .milliseconds(50))
            }
            print("Playback", name, player.currentTime().seconds, player.currentItem?.error?.localizedDescription ?? "")
            XCTAssertGreaterThan(player.currentTime().seconds, 0.1, name)
            player.pause()
            player.replaceCurrentItem(with: nil)
        }
    }

    @MainActor func testMediaPlayback330() async throws {
        guard let movie = ProcessInfo.processInfo.environment["DRIFT_TEST_MOVIE"] else {
            throw XCTSkip("Set DRIFT_TEST_MOVIE to a local 4-second MP4")
        }
        let dir = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        stateDir = dir
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        let binary = URL(fileURLWithPath: #filePath).deletingLastPathComponent().deletingLastPathComponent()
            .deletingLastPathComponent().appendingPathComponent("engine/build/drift-engine")
        let embedded = EmbeddedEngine(stateDir: dir, socketPath: "/tmp/movie-\(UUID()).sock", binaryURL: binary)
        engine = embedded
        _ = try await embedded.start()
        let payload = try Data(contentsOf: URL(fileURLWithPath: movie))
        var pieces = Data()
        for start in stride(from: 0, to: payload.count, by: 16384) {
            pieces.append(contentsOf: Insecure.SHA1.hash(data: payload[start..<min(start + 16384,payload.count)]))
        }
        var info = Data("d6:lengthi\(payload.count)e4:name8:clip.mp412:piece lengthi16384e6:pieces\(pieces.count):".utf8)
        info.append(pieces)
        info.append(UInt8(ascii: "e"))
        let hash = Insecure.SHA1.hash(data: info).map { String(format: "%02x", $0) }.joined()
        let torrent = dir.appendingPathComponent("clip.torrent")
        try (Data("d4:info".utf8) + info + Data("e".utf8)).write(to: torrent)
        _ = embedded.addTorrent(source: .torrentFile(torrent), options: AddOptions(savePath: dir.path, startAutomatically: false))
        for _ in 0..<100 {
            if (try? await embedded.hasBoostPiece(id: hash, piece: 0)) == false { break }
            try await Task.sleep(for: .milliseconds(50))
        }
        let file = try XCTUnwrap(embedded.loadTorrents().first { $0.id == hash })
        XCTAssertEqual(file.primaryExtension, "mp4")
        let metadata = await DownloadCenter.localMetadata(torrent)
        XCTAssertEqual(metadata.primary, "mp4")
        XCTAssertEqual(metadata.name, "clip.mp4")
        let source = MediaLoader(id: hash, index: 0, file: FileRow(name: "clip.mp4", size: file.size, progress: 1, priority: .normal), engine: embedded)
        defer { source.stop() }
        let asset = MediaPlayer.asset(for: "clip.mp4")
        asset.resourceLoader.setDelegate(source, queue: .main)
        var buffered = false
        source.buffering = { waiting, _ in if waiting { buffered = true } }
        let feed = Task {
            for _ in 0..<50 where !buffered { try await Task.sleep(for: .milliseconds(20)) }
            for start in stride(from: 0, to: payload.count, by: 16384) {
                _ = try await embedded.submitBoostPiece(id: hash, piece: start / 16384,
                    data: payload.subdata(in: start..<min(start + 16384, payload.count)))
                try await Task.sleep(for: .milliseconds(40))
            }
        }
        defer { feed.cancel() }
        let duration = try await asset.load(.duration)
        try await feed.value
        XCTAssertTrue(buffered)
        XCTAssertGreaterThan(duration.seconds, 3)
        let generator = AVAssetImageGenerator(asset: asset)
        for second in [0,3,1] {
            let image = try await generator.image(at: CMTime(seconds: Double(second), preferredTimescale: 600))
            XCTAssertGreaterThan(image.image.width, 0)
        }
        _ = NSApplication.shared
        let media = MediaPlayer()
        let window = try XCTUnwrap(media.makeWindow(id: hash, index: 0, file: source.file, engine: embedded))
        let view = try XCTUnwrap(window.contentView as? AVPlayerView)
        XCTAssertTrue(view.allowsPictureInPicturePlayback)
        let player = try XCTUnwrap(view.player)
        window.setFrameOrigin(NSPoint(x: -4000, y: 200))
        window.orderFront(nil)
        player.play()
        for _ in 0..<100 where player.currentTime().seconds < 0.2 {
            try await Task.sleep(for: .milliseconds(50))
        }
        XCTAssertGreaterThan(player.currentTime().seconds, 0.1)
        player.pause()
        let seek = await player.seek(to: CMTime(seconds: 2, preferredTimescale: 600))
        XCTAssertTrue(seek)
        window.close()
        XCTAssertNil(player.currentItem)
    }

    private func waitUntil(
        timeout: TimeInterval,
        condition: @escaping () async -> Bool
    ) async throws -> Bool {
        let deadline = Date().addingTimeInterval(timeout)
        while Date() < deadline {
            if await condition() { return true }
            try await Task.sleep(nanoseconds: 100_000_000)
        }
        return await condition()
    }
}

private final class BoostFixtureURLProtocol: URLProtocol {
    static let payload = Data((0..<18_445).map { UInt8(truncatingIfNeeded: $0) })
    static let firstSize = 6_000

    override class func canInit(with request: URLRequest) -> Bool { true }
    override class func canonicalRequest(for request: URLRequest) -> URLRequest { request }

    override func startLoading() {
        guard let url = request.url, let header = request.value(forHTTPHeaderField: "Range"),
              header.hasPrefix("bytes=") else {
            client?.urlProtocol(self, didFailWithError: URLError(.badServerResponse))
            return
        }
        let file: Data
        switch url.path() {
        case "/mirror/boost/a.bin": file = Data(Self.payload.prefix(Self.firstSize))
        case "/mirror/boost/b.bin": file = Data(Self.payload.dropFirst(Self.firstSize))
        default:
            client?.urlProtocol(self, didFailWithError: URLError(.fileDoesNotExist))
            return
        }
        let offsets = header.dropFirst(6).split(separator: "-").compactMap { Int($0) }
        guard offsets.count == 2, offsets[0] >= 0, offsets[0] <= offsets[1], offsets[1] < file.count else {
            client?.urlProtocol(self, didFailWithError: URLError(.badServerResponse))
            return
        }
        let body = file.subdata(in: offsets[0]..<(offsets[1] + 1))
        let response = HTTPURLResponse(url: url, statusCode: 206, httpVersion: "HTTP/1.1", headerFields: [
            "Content-Range": "bytes \(offsets[0])-\(offsets[1])/\(file.count)",
            "Content-Length": "\(body.count)",
        ])!
        client?.urlProtocol(self, didReceive: response, cacheStoragePolicy: .notAllowed)
        client?.urlProtocol(self, didLoad: body)
        client?.urlProtocolDidFinishLoading(self)
    }

    override func stopLoading() {}
}

private final class MetadataLimitURLProtocol: URLProtocol {
    static let overLimit = 20 * 1024 * 1024 + 1

    override class func canInit(with request: URLRequest) -> Bool { true }
    override class func canonicalRequest(for request: URLRequest) -> URLRequest { request }

    override func startLoading() {
        guard let url = request.url else { return }
        let declaresLength = url.lastPathComponent == "declared.torrent"
        let headers = declaresLength ? ["Content-Length": String(Self.overLimit)] : nil
        let response = HTTPURLResponse(url: url, statusCode: 200, httpVersion: "HTTP/1.1", headerFields: headers)!
        client?.urlProtocol(self, didReceive: response, cacheStoragePolicy: .notAllowed)
        if !declaresLength {
            let chunk = Data(repeating: 0, count: 1024 * 1024)
            for _ in 0..<20 { client?.urlProtocol(self, didLoad: chunk) }
            client?.urlProtocol(self, didLoad: Data([0]))
        }
        client?.urlProtocolDidFinishLoading(self)
    }

    override func stopLoading() {}
}
