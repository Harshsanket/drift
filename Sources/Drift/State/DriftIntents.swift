// SPDX-License-Identifier: GPL-3.0-only
import AppIntents
import Foundation

enum DriftCommand: Sendable {
    case download(String?), pause, resume, active, progress(String), limits(Int,Int)
    case schedule(String,Date), create(URL), verify(URL,String), focus(DriftFocus?)
    @MainActor static var handler: ((DriftCommand) async throws -> String)?
    @MainActor func run() async throws -> String {
        guard let handler = Self.handler else { throw DriftIntentError("Open Drift and try again.") }
        return try await handler(self)
    }
}

struct DriftIntentError: LocalizedError {
    let errorDescription: String?
    init(_ reason: String) { errorDescription = reason }
}

struct DriftDownloadIntent: AppIntent {
    static let title: LocalizedStringResource = "Download with Drift"
    @Parameter(title: "Magnet link or download URL", requestValueDialog: "Which link should Drift download?")
    var link: String
    static var parameterSummary: some ParameterSummary { Summary("Download \(\.$link)") }
    func perform() async throws -> some IntentResult & ReturnsValue<String> {
        .result(value: try await DriftCommand.download(link).run())
    }
}
struct DriftClipboardIntent: AppIntent {
    static let title: LocalizedStringResource = "Download from Clipboard"
    static let authenticationPolicy: IntentAuthenticationPolicy = .requiresLocalDeviceAuthentication
    func perform() async throws -> some IntentResult & ReturnsValue<String> {
        .result(value: try await DriftCommand.download(nil).run())
    }
}
struct DriftPauseIntent: AppIntent {
    static let title: LocalizedStringResource = "Pause All Transfers"
    func perform() async throws -> some IntentResult { _ = try await DriftCommand.pause.run(); return .result() }
}
struct DriftResumeIntent: AppIntent {
    static let title: LocalizedStringResource = "Resume All Transfers"
    func perform() async throws -> some IntentResult { _ = try await DriftCommand.resume.run(); return .result() }
}
struct DriftActiveIntent: AppIntent {
    static let title: LocalizedStringResource = "Get Active Downloads"
    static let authenticationPolicy: IntentAuthenticationPolicy = .requiresLocalDeviceAuthentication
    func perform() async throws -> some IntentResult & ReturnsValue<[String]> {
        let list = try await DriftCommand.active.run()
        return .result(value: list.split(separator: "\n").map(String.init))
    }
}
struct DriftProgressIntent: AppIntent {
    static let title: LocalizedStringResource = "Get Download Progress"
    @Parameter(title: "Download name or ID") var name: String
    func perform() async throws -> some IntentResult & ReturnsValue<Double> {
        let value = try await DriftCommand.progress(name).run()
        guard let percent = Double(value) else { throw DriftIntentError("Progress unavailable.") }
        return .result(value: percent)
    }
}
struct DriftLimitsIntent: AppIntent {
    static let title: LocalizedStringResource = "Set Standard Torrent Speed Limits"
    @Parameter(title: "Download KiB/s (0 for unlimited)") var down: Int
    @Parameter(title: "Upload KiB/s (0 for unlimited)") var up: Int
    func perform() async throws -> some IntentResult {
        _ = try await DriftCommand.limits(down, up).run()
        return .result()
    }
}
struct DriftScheduleIntent: AppIntent {
    static let title: LocalizedStringResource = "Schedule Download Until Finished"
    @Parameter(title: "Download name or ID") var name: String
    @Parameter(title: "Start") var date: Date
    func perform() async throws -> some IntentResult {
        _ = try await DriftCommand.schedule(name,date).run()
        return .result()
    }
}
struct DriftCreateIntent: AppIntent {
    static let title: LocalizedStringResource = "Create Torrent from File"
    @Parameter(title: "Source file") var file: IntentFile
    func perform() async throws -> some IntentResult & ReturnsValue<IntentFile> {
        guard let url = file.fileURL else { throw DriftIntentError("Choose a local file.") }
        let output = try await DriftCommand.create(url).run()
        return .result(value: IntentFile(fileURL: URL(fileURLWithPath: output)))
    }
}
struct DriftVerifyIntent: AppIntent {
    static let title: LocalizedStringResource = "Verify SHA-256 Checksum"
    @Parameter(title: "File") var file: IntentFile
    @Parameter(title: "Expected SHA-256") var expected: String
    func perform() async throws -> some IntentResult & ReturnsValue<Bool> {
        guard let url = file.fileURL else { throw DriftIntentError("Choose a local file.") }
        return .result(value: try await DriftCommand.verify(url,expected).run() == "true")
    }
}

enum DriftFocus: String, AppEnum {
    case pause, alternative, quiet, full
    static let typeDisplayRepresentation = TypeDisplayRepresentation(name: "Transfer behavior")
    static let caseDisplayRepresentations: [Self:DisplayRepresentation] = [
        .pause: "Pause transfers", .alternative: "Use alternative torrent limits",
        .quiet: "Silence notifications", .full: "Unlimited torrent speed"
    ]
}
struct DriftFocusIntent: SetFocusFilterIntent {
    static let title: LocalizedStringResource = "Drift Transfers"
    static let description = IntentDescription("Adjust transfers or silence notifications during this Focus.")
    @Parameter(title: "While focused") var behavior: DriftFocus?
    var displayRepresentation: DisplayRepresentation { DisplayRepresentation(title: "Drift Transfers") }
    func perform() async throws -> some IntentResult {
        _ = try await DriftCommand.focus(behavior).run()
        return .result()
    }
}

struct DriftShortcuts: AppShortcutsProvider {
    static var appShortcuts: [AppShortcut] {
        AppShortcut(intent: DriftDownloadIntent(), phrases: ["Download with \(.applicationName)"], shortTitle: "Download with Drift", systemImageName: "arrow.down.circle")
        AppShortcut(intent: DriftClipboardIntent(), phrases: ["Download from clipboard with \(.applicationName)"], shortTitle: "Download from Clipboard", systemImageName: "doc.on.clipboard")
        AppShortcut(intent: DriftPauseIntent(), phrases: ["Pause transfers in \(.applicationName)"], shortTitle: "Pause All Transfers", systemImageName: "pause.circle")
        AppShortcut(intent: DriftResumeIntent(), phrases: ["Resume transfers in \(.applicationName)"], shortTitle: "Resume All Transfers", systemImageName: "play.circle")
    }
}
