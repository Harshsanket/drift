// SPDX-License-Identifier: GPL-3.0-only
import Foundation
import XCTest
@testable import Drift

final class QBitParityFeaturesTests: XCTestCase {
    private var tempDirs: [URL] = []
    private var engine: EmbeddedEngine?

    override func tearDown() async throws {
        if let engine { await engine.stop() }
        engine = nil
        for dir in tempDirs {
            try? FileManager.default.removeItem(at: dir)
        }
        tempDirs.removeAll()
        try await super.tearDown()
    }

    private func makeTempDir(prefix: String) throws -> URL {
        let dir = FileManager.default.temporaryDirectory
            .appendingPathComponent("\(prefix)-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        tempDirs.append(dir)
        return dir
    }

    func testRSS2ParserAndRuleMatcher() throws {
        let xml = """
        <?xml version="1.0" encoding="UTF-8"?>
        <rss version="2.0">
          <channel>
            <title>Ubuntu Releases</title>
            <item>
              <title>Ubuntu 24.04.1 LTS Desktop amd64 S01E02</title>
              <guid>ubuntu-2404-1</guid>
              <link>https://releases.ubuntu.com/24.04/</link>
              <pubDate>Mon, 01 Jan 2026 12:00:00 +0000</pubDate>
              <description>Official ISO image</description>
              <enclosure url="https://releases.ubuntu.com/24.04/ubuntu.torrent" length="5242880" type="application/x-bittorrent" />
            </item>
            <item>
              <title>Ubuntu 24.10 beta Desktop amd64 S01E03</title>
              <guid>ubuntu-2410-beta</guid>
              <link>magnet:?xt=urn:btih:0123456789abcdef0123456789abcdef01234567&amp;dn=ubuntu-beta</link>
            </item>
          </channel>
        </rss>
        """
        let parsed = try FeedXMLParser.parse(data: Data(xml.utf8))
        XCTAssertEqual(parsed.title, "Ubuntu Releases")
        XCTAssertEqual(parsed.articles.count, 2)
        XCTAssertEqual(parsed.articles[0].torrentURL, "https://releases.ubuntu.com/24.04/ubuntu.torrent")
        XCTAssertEqual(parsed.articles[0].sizeBytes, 5_242_880)
        XCTAssertTrue(parsed.articles[1].torrentURL.hasPrefix("magnet:?xt="))

        var rule = RSSAutoRule(
            name: "Ubuntu LTS",
            mustContain: "*Ubuntu*LTS*",
            mustNotContain: "*beta*",
            episodeFilter: "1x01-05",
            smartFilter: true
        )
        XCTAssertTrue(RSSRuleMatcher.matches(rule: rule, article: parsed.articles[0]))
        XCTAssertFalse(RSSRuleMatcher.matches(rule: rule, article: parsed.articles[1]))

        // Smart filter suppresses duplicate S01E02 once recorded.
        rule.matchedEpisodes = ["S01E02"]
        XCTAssertFalse(RSSRuleMatcher.matches(rule: rule, article: parsed.articles[0]))
    }

    @MainActor
    func testRSSManagerFetchesFileFeedAndTriggersAutoRule() async throws {
        let dir = try makeTempDir(prefix: "drift-rss-mgr")
        let feedFile = dir.appendingPathComponent("feed.xml")
        let xml = """
        <?xml version="1.0" encoding="UTF-8"?>
        <rss version="2.0">
          <channel>
            <title>Test Feed</title>
            <item>
              <title>Arch Linux 2026.12.01 x86_64</title>
              <guid>arch-2026-12</guid>
              <link>magnet:?xt=urn:btih:1111111111111111111111111111111111111111&amp;dn=arch</link>
            </item>
          </channel>
        </rss>
        """
        try Data(xml.utf8).write(to: feedFile)

        let defaultsName = "drift.rss.test.\(UUID().uuidString)"
        let defaults = UserDefaults(suiteName: defaultsName)!
        defer { defaults.removePersistentDomain(forName: defaultsName) }

        let mgr = RSSManager(
            defaults: defaults,
            stateURL: dir.appendingPathComponent("rss-state.json")
        )
        var downloaded: [(String, AddOptions)] = []
        mgr.start { source, options, finish in
            defer { finish(true) }
            if case .magnetOrURL(let uri) = source {
                downloaded.append((uri, options))
            }
        }
        mgr.addRule(RSSAutoRule(
            name: "Arch Rule",
            mustContain: "*Arch*Linux*",
            assignedCategory: "Linux",
            sequential: true
        ))
        let feed = mgr.addFeed(name: "", url: feedFile.absoluteString)
        await mgr.refreshFeed(id: feed.id)

        XCTAssertEqual(mgr.feeds.first?.name, "Test Feed")
        XCTAssertEqual(mgr.feeds.first?.articles.count, 1)
        XCTAssertEqual(downloaded.count, 1)
        XCTAssertTrue(downloaded[0].0.contains("1111111111111111111111111111111111111111"))
        XCTAssertEqual(downloaded[0].1.category, "Linux")
        XCTAssertTrue(downloaded[0].1.sequentialDownload)
        mgr.stop()
    }

    func testAtomParser() throws {
        let atom = """
        <?xml version="1.0" encoding="utf-8"?>
        <feed xmlns="http://www.w3.org/2005/Atom">
          <title>Debian ISOs</title>
          <entry>
            <title>debian-12.9-amd64-netinst.iso</title>
            <id>urn:uuid:debian-12-9</id>
            <updated>2026-02-01T10:00:00Z</updated>
            <link rel="enclosure" type="application/x-bittorrent" href="https://cdimage.debian.org/debian.torrent" length="671088640"/>
            <summary>Debian Netinst</summary>
          </entry>
        </feed>
        """
        let parsed = try FeedXMLParser.parse(data: Data(atom.utf8))
        XCTAssertEqual(parsed.title, "Debian ISOs")
        XCTAssertEqual(parsed.articles.count, 1)
        XCTAssertEqual(parsed.articles[0].torrentURL, "https://cdimage.debian.org/debian.torrent")
        XCTAssertEqual(parsed.articles[0].sizeBytes, 671_088_640)
    }

    func testSpeedSchedulerWindows() {
        var cal = Calendar(identifier: .gregorian)
        cal.timeZone = TimeZone(secondsFromGMT: 0)!

        // 2026-12-11 is a Friday (weekday 6)
        let morning = cal.date(from: DateComponents(year: 2026, month: 12, day: 11, hour: 10, minute: 30))!
        let evening = cal.date(from: DateComponents(year: 2026, month: 12, day: 11, hour: 23, minute: 15))!

        let daySchedule = SpeedSettings.ScheduleConfig(
            enabled: true,
            startMinutes: 9 * 60,
            endMinutes: 18 * 60,
            weekdays: [6]
        )
        XCTAssertTrue(daySchedule.isActive(at: morning, calendar: cal))
        XCTAssertFalse(daySchedule.isActive(at: evening, calendar: cal))

        let overnightSchedule = SpeedSettings.ScheduleConfig(
            enabled: true,
            startMinutes: 22 * 60,
            endMinutes: 7 * 60,
            weekdays: [6]
        )
        XCTAssertTrue(overnightSchedule.isActive(at: evening, calendar: cal))
        let saturdayEarly = cal.date(from: DateComponents(year: 2026, month: 12, day: 12, hour: 3, minute: 0))!
        XCTAssertTrue(overnightSchedule.isActive(at: saturdayEarly, calendar: cal))
    }

    @MainActor
    func testWatchedFolderMonitorScansAndDeletes() throws {
        let dir = try makeTempDir(prefix: "drift-watch")
        let torrentFile = dir.appendingPathComponent("sample.torrent")
        try Data("d4:infode".utf8).write(to: torrentFile)

        let defaultsName = "drift.test.\(UUID().uuidString)"
        let defaults = UserDefaults(suiteName: defaultsName)!
        defer { defaults.removePersistentDomain(forName: defaultsName) }

        let monitor = WatchedFolderMonitor(defaults: defaults)
        var captured: [(URL, AddOptions)] = []
        monitor.start { source, options, finish in
            guard case .torrentFile(let url) = source else { return XCTFail() }
            captured.append((url, options))
            finish(true)
        }
        monitor.addRule(WatchedFolderRule(
            folderPath: dir.path,
            enabled: true,
            savePath: "/tmp/watch-out",
            category: "Linux",
            tags: ["iso"],
            startAutomatically: false,
            deleteAfterAdd: true
        ))

        XCTAssertEqual(captured.count, 1)
        XCTAssertEqual(captured[0].0.lastPathComponent, "sample.torrent")
        XCTAssertEqual(captured[0].1.category, "Linux")
        XCTAssertEqual(captured[0].1.tags, ["iso"])
        XCTAssertFalse(captured[0].1.startAutomatically)
        XCTAssertFalse(FileManager.default.fileExists(atPath: torrentFile.path))
    }

    @MainActor
    func testCompletionCommandExpansionEscapesShellChars() {
        let torrent = TorrentSummary(
            id: "abcd1234",
            name: "My 'Release' 2026",
            status: .seeding,
            progress: 1.0,
            size: 1024,
            downloadSpeed: 0,
            uploadSpeed: 0,
            category: "Movies",
            tags: ["hd", "x265"],
            savePath: "/Users/test/Downloads"
        )
        let cmd = CompletionMonitor.expandCommand("echo %N %L %I %Z", torrent: torrent)
        XCTAssertTrue(cmd.contains("'My '\\''Release'\\'' 2026'"))
        XCTAssertTrue(cmd.contains("'Movies'"))
        XCTAssertTrue(cmd.contains("'abcd1234'"))
        XCTAssertTrue(cmd.contains("1024"))
    }

    func testEmbeddedEngineSessionSettingsStatsAndCreateTorrent() async throws {
        let root = URL(fileURLWithPath: FileManager.default.currentDirectoryPath)
        let binary = root.appendingPathComponent("engine/build/drift-engine")
        guard FileManager.default.isExecutableFile(atPath: binary.path) else {
            throw XCTSkip("engine/build/drift-engine missing — run engine/build.sh first")
        }

        let dir = try makeTempDir(prefix: "drift-parity-eng")
        let socket = "/tmp/drift-parity-\(UUID().uuidString.prefix(8)).sock"
        let embedded = EmbeddedEngine(stateDir: dir, socketPath: socket, binaryURL: binary)
        engine = embedded

        _ = try await embedded.start()
        let info = embedded.engineVersionInfo()
        XCTAssertEqual(info.engine, "drift-engine")
        XCTAssertEqual(info.version, "0.2.0")
        XCTAssertTrue(info.libtorrent.hasPrefix("2.1.3"), "Expected libtorrent 2.1.3+, got \(info.libtorrent)")

        var settings = try await embedded.sessionSettings()
        settings.connectionsLimit = 333
        settings.enablePeX = false
        settings.encryptionMode = "require"
        settings.aioThreads = 6
        settings.autoRecheckOnCompletion = true
        settings.defaultTrackers = ["udp://tracker.example.org:6969/announce"]
        settings.outgoingInterface = "en0,en5"

        let applied = try await embedded.updateSessionSettings(settings)
        XCTAssertEqual(applied.connectionsLimit, 333)
        XCTAssertFalse(applied.enablePeX)
        XCTAssertEqual(applied.encryptionMode, "require")
        XCTAssertEqual(applied.aioThreads, 6)
        XCTAssertTrue(applied.autoRecheckOnCompletion)
        XCTAssertEqual(applied.defaultTrackers, ["udp://tracker.example.org:6969/announce"])
        XCTAssertEqual(applied.outgoingInterface, "en0,en5")
        let readback = try await embedded.sessionSettings()
        XCTAssertEqual(readback.outgoingInterface, "en0,en5")

        let stats = embedded.engineStatistics()
        XCTAssertNotNil(stats)
        XCTAssertEqual(stats?.encryptionMode, "require")
        XCTAssertEqual(stats?.pexEnabled, false)

        // Create a real .torrent file and verify startSeeding adds it
        let payloadFile = dir.appendingPathComponent("payload.bin")
        try Data(repeating: 0xAB, count: 64 * 1024).write(to: payloadFile)
        let outTorrent = dir.appendingPathComponent("payload.torrent")

        let created = try await embedded.createTorrent(CreateTorrentRequest(
            sourcePath: payloadFile.path,
            outputPath: outTorrent.path,
            pieceSize: 16 * 1024,
            isPrivate: true,
            startSeeding: true,
            comment: "Drift test",
            trackers: ["udp://private.example.org:6969/announce"]
        ))
        XCTAssertTrue(FileManager.default.fileExists(atPath: created.outputPath))
        let privateID = try XCTUnwrap(created.torrentID)
        let details = await embedded.fetchDetails(for: privateID)
        XCTAssertEqual(details.general.isPrivate, true)
        XCTAssertEqual(details.trackers.map(\.url), ["udp://private.example.org:6969/announce"])
    }

    func testTorrentMirrorDiscoveryAndNetworkInterfaces() async {
        let ubuntuSeeds = TorrentMirrorDiscovery.candidateWebSeeds(
            sourceURL: "https://releases.ubuntu.com/24.04/ubuntu-24.04-desktop-amd64.iso.torrent"
        )
        XCTAssertEqual(ubuntuSeeds, ["https://releases.ubuntu.com/24.04/"])

        let archiveSeeds = TorrentMirrorDiscovery.candidateWebSeeds(
            sourceURL: nil,
            comment: "Hosted at https://archive.org/details/ubuntu-sample-iso"
        )
        XCTAssertEqual(archiveSeeds, ["https://archive.org/download/ubuntu-sample-iso/"])

        let names = NetworkInterfaces.localNames()
        XCTAssertFalse(names.isEmpty)
        let choices = await NetworkInterfaces.activeChoices()
        XCTAssertFalse(choices.isEmpty)
    }
}
