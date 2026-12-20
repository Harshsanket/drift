// SPDX-License-Identifier: GPL-3.0-only
import Foundation
import Observation

/// Two saved global transfer profiles. Settings fields are edited in KiB/s.
@MainActor
@Observable
final class SpeedSettings {
    struct Limits: Codable, Equatable {
        var download: Int64
        var upload: Int64

        static let maximum = Int64(Int32.max)

        init(download: Int64, upload: Int64) {
            self.download = min(max(0, download), Self.maximum)
            self.upload = min(max(0, upload), Self.maximum)
        }

        init(downloadKiB: Int64, uploadKiB: Int64) {
            let maxKiB = Self.maximum / 1024
            self.init(
                download: min(max(0, downloadKiB), maxKiB) * 1024,
                upload: min(max(0, uploadKiB), maxKiB) * 1024
            )
        }
    }

    struct ScheduleConfig: Codable, Equatable {
        var condition: String?
        var enabled: Bool = false
        /// Minutes since midnight (0...1439). Default 09:00 -> 18:00.
        var startMinutes: Int = 9 * 60
        var endMinutes: Int = 18 * 60
        /// Calendar weekday numbers (1 = Sunday ... 7 = Saturday).
        var weekdays: Set<Int> = [1, 2, 3, 4, 5, 6, 7]

        func isActive(at date: Date, calendar: Calendar = .current) -> Bool {
            guard enabled, !weekdays.isEmpty else { return false }
            let comps = calendar.dateComponents([.weekday, .hour, .minute], from: date)
            guard let weekday = comps.weekday, let hour = comps.hour, let minute = comps.minute else {
                return false
            }
            let nowMinutes = hour * 60 + minute
            if startMinutes == endMinutes {
                return weekdays.contains(weekday)
            }
            if startMinutes < endMinutes {
                return weekdays.contains(weekday) && nowMinutes >= startMinutes && nowMinutes < endMinutes
            }
            // Overnight window (e.g. 22:00 -> 07:00): after start on today, OR before end if yesterday was active.
            if nowMinutes >= startMinutes && weekdays.contains(weekday) {
                return true
            }
            if nowMinutes < endMinutes {
                let yesterday = weekday == 1 ? 7 : weekday - 1
                return weekdays.contains(yesterday)
            }
            return false
        }
    }

    private struct Profiles: Codable {
        var standard: Limits
        var alternative: Limits
        var alternativeEnabled = false
        var schedule: ScheduleConfig?
    }

    static let shared = SpeedSettings()
    private static let profilesKey = "drift.transferLimitProfiles"
    private let defaults: UserDefaults
    private var profiles: Profiles?

    var downloadLimit: Int64 = 0
    var uploadLimit: Int64 = 0
    var alternativeDownloadLimit: Int64 = 1024
    var alternativeUploadLimit: Int64 = 256
    var schedule = ScheduleConfig()
    var errorMessage: String?

    var loaded: Bool { profiles != nil }
    var alternativeEnabled: Bool { profiles?.alternativeEnabled ?? false }
    private var timer: Task<Void,Never>?
    private(set) var temporaryUntil: Date?
    func temporaryAlternative(seconds: Int, sync: @escaping @MainActor () -> Void) {
        timer?.cancel()
        // Start the interval at the user's action, even if the main actor
        // is busy rendering a large library before the task starts.
        let deadline = ContinuousClock.now.advanced(by: .seconds(max(0, seconds)))
        temporaryUntil = seconds > 0 ? Date().addingTimeInterval(Double(seconds)) : nil
        sync()
        guard seconds > 0 else { return }
        timer = Task { [weak self] in
            if ContinuousClock.now < deadline {
                do { try await Task.sleep(until: deadline, clock: .continuous) } catch { return }
            }
            guard !Task.isCancelled, let self else { return }
            self.temporaryUntil = nil
            sync()
        }
    }

    var networkMode: String {
        didSet { defaults.set(networkMode, forKey: "speed.networkMode") }
    }
    private(set) var expensive = false
    private(set) var constrained = false
    var networkAlternative: Bool {
        (networkMode == "Metered" && expensive) || (networkMode == "Low Data" && constrained)
            || (networkMode == "Either" && (expensive || constrained))
    }
    func updateNetwork(expensive: Bool, constrained: Bool) -> Bool {
        let before = activeLimits
        self.expensive = expensive
        self.constrained = constrained
        if schedule.condition != nil { evaluateSchedule() }
        return activeLimits != before
    }
    var focus: DriftFocus?
    var powerThrottled = false
    func setStandard(download: Int64, upload: Int64) {
        guard var profiles else { return }
        profiles.standard = Limits(downloadKiB: download, uploadKiB: upload)
        store(profiles)
    }
    var activeLimits: Limits? {
        guard let profiles else { return nil }
        if focus == .full && !powerThrottled && !networkAlternative && (temporaryUntil ?? .distantPast) <= .now {
            return Limits(download: 0, upload: 0)
        }
        return focus == .alternative || (temporaryUntil.map { $0 > Date.now } ?? false) || powerThrottled || networkAlternative || profiles.alternativeEnabled ? profiles.alternative : profiles.standard
    }

    init(defaults: UserDefaults = .standard) {
        self.defaults = defaults
        networkMode = defaults.string(forKey: "speed.networkMode") ?? "Off"
        if let data = defaults.data(forKey: Self.profilesKey),
           let saved = try? JSONDecoder().decode(Profiles.self, from: data) {
            profiles = saved
            loadFields(from: saved)
        }
    }

    func migrate(standard: Limits) {
        guard profiles == nil else { return }
        store(Profiles(standard: standard, alternative: Limits(
            downloadKiB: alternativeDownloadLimit, uploadKiB: alternativeUploadLimit
        )))
    }

    func saveEdits() {
        guard var profiles else { return }
        let edited = Limits(downloadKiB: downloadLimit, uploadKiB: uploadLimit)
        profiles.standard = Limits(
            download: downloadLimit == profiles.standard.download / 1024 ? profiles.standard.download : edited.download,
            upload: uploadLimit == profiles.standard.upload / 1024 ? profiles.standard.upload : edited.upload
        )
        profiles.alternative = Limits(downloadKiB: alternativeDownloadLimit, uploadKiB: alternativeUploadLimit)
        profiles.schedule = schedule
        store(profiles)
    }

    func saveSchedule(_ updated: ScheduleConfig) {
        schedule = updated
        if var profiles {
            profiles.schedule = updated
            persist(profiles)
        }
    }

    /// Returns true if the scheduler changed `alternativeEnabled`.
    @discardableResult
    func evaluateSchedule(at date: Date = Date(), calendar: Calendar = .current) -> Bool {
        guard var profiles, schedule.enabled else { return false }
        let matches = switch schedule.condition {
        case "Metered": expensive
        case "Low Data": constrained
        case "Unrestricted": !expensive && !constrained
        default: true
        }
        let desired = matches && schedule.isActive(at: date, calendar: calendar)
        guard desired != profiles.alternativeEnabled else { return false }
        profiles.alternativeEnabled = desired
        persist(profiles)
        return true
    }

    func setAlternativeEnabled(_ enabled: Bool) {
        guard var profiles, profiles.alternativeEnabled != enabled else { return }
        profiles.alternativeEnabled = enabled
        persist(profiles)
    }

    func toggleAlternative() {
        guard var profiles else { return }
        profiles.alternativeEnabled.toggle()
        persist(profiles)
    }

    private func store(_ profiles: Profiles) {
        persist(profiles)
        loadFields(from: profiles)
    }

    private func persist(_ profiles: Profiles) {
        self.profiles = profiles
        if let data = try? JSONEncoder().encode(profiles) {
            defaults.set(data, forKey: Self.profilesKey)
        }
    }

    private func loadFields(from profiles: Profiles) {
        downloadLimit = profiles.standard.download / 1024
        uploadLimit = profiles.standard.upload / 1024
        alternativeDownloadLimit = profiles.alternative.download / 1024
        alternativeUploadLimit = profiles.alternative.upload / 1024
        schedule = profiles.schedule ?? ScheduleConfig()
    }
}
