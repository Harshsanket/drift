// SPDX-License-Identifier: GPL-3.0-only
import Foundation
import Observation
import Darwin

@MainActor
protocol ClosedLidProtecting {
    func setActive(_ active: Bool)
}

/// Keeps the private clamshell control in a separate process so app death
/// closes its lease pipe and restores normal lid sleep.
@MainActor
@Observable
final class ClosedLidController: ClosedLidProtecting {
    static let shared = ClosedLidController()
    private(set) var statusText = "Closed-lid protection is ready when a transfer starts."
    private(set) var isActive = false
    private var wanted = false
    private var lastHeartbeat = ContinuousClock.now
    private var recovery: Process?
    private var process: Process?
    private var lease: FileHandle?
    private var output = ""

    init() {
        if UserDefaults.standard.bool(forKey: "power.lidLeaseDirty") {
            let helper = Bundle.main.bundleURL.appendingPathComponent("Contents/MacOS/drift-power-helper")
            if FileManager.default.isExecutableFile(atPath: helper.path) { restoreAfterHelperFailure(helper: helper) }
        }
    }

    func setActive(_ active: Bool) {
        if !active && !wanted && lease == nil { return }
        wanted = active
        guard active else {
            if let lease { try? lease.close() }
            lease = nil
            isActive = false
            statusText = process == nil ? "Closed-lid protection is ready when a transfer starts." : "Restoring normal lid sleep…"
            return
        }
        guard recovery == nil else { return }
        if process != nil {
            guard lastHeartbeat.duration(to: .now) >= .seconds(2) else { return }
            lastHeartbeat = .now
            do { try lease?.write(contentsOf: Data("K".utf8)) }
            catch { try? lease?.close(); lease = nil; isActive = false; statusText = "Closed-lid protection was interrupted. Retrying…" }
            return
        }
        let helper = Bundle.main.bundleURL.appendingPathComponent("Contents/MacOS/drift-power-helper")
        guard FileManager.default.isExecutableFile(atPath: helper.path) else {
            statusText = "Closed-lid protection is unavailable. Reinstall the complete Drift app."
            return
        }
        let child = Process()
        let input = Pipe()
        let response = Pipe()
        child.executableURL = helper
        child.arguments = ["--lease"]
        child.standardInput = input
        child.standardOutput = response
        child.standardError = FileHandle.nullDevice
        output = ""
        statusText = "Starting closed-lid protection…"
        response.fileHandleForReading.readabilityHandler = { [weak self] handle in
            let data = handle.availableData
            if data.isEmpty { handle.readabilityHandler = nil; return }
            Task { @MainActor in
                guard let self, self.process === child else { return }
                self.output += String(decoding: data, as: UTF8.self)
                if self.output.contains("READY\n"), self.wanted, self.lease != nil {
                    self.isActive = true
                    self.statusText = "Closed-lid protection is active for your transfers."
                }
            }
        }
        child.terminationHandler = { [weak self] child in
            Task { @MainActor in
                guard let self, self.process === child else { return }
                response.fileHandleForReading.readabilityHandler = nil
                try? self.lease?.close()
                self.lease = nil
                self.process = nil
                self.isActive = false
                self.statusText = self.wanted || child.terminationStatus != 0
                    ? "Closed-lid protection stopped unexpectedly. Keep the lid open until protection is active."
                    : "Closed-lid protection is ready when a transfer starts."
                writeProbeLog("[power] lid helper exited status=\(child.terminationStatus)")
                if child.terminationReason == .uncaughtSignal || child.terminationStatus == 74 {
                    self.restoreAfterHelperFailure(helper: helper)
                } else if child.terminationStatus == 0 {
                    UserDefaults.standard.set(false, forKey: "power.lidLeaseDirty")
                    if self.wanted { self.setActive(true) }
                }
            }
        }
        do {
            UserDefaults.standard.set(true, forKey: "power.lidLeaseDirty")
            try child.run()
            try input.fileHandleForReading.close()
            try response.fileHandleForWriting.close()
            process = child
            lease = input.fileHandleForWriting
            _ = fcntl(input.fileHandleForWriting.fileDescriptor, F_SETNOSIGPIPE, 1)
            try lease?.write(contentsOf: Data("K".utf8))
        } catch {
            try? input.fileHandleForWriting.close()
            response.fileHandleForReading.readabilityHandler = nil
            isActive = false
            statusText = "Closed-lid protection could not start. Keep the lid open and try again."
            writeProbeLog("[power] lid helper launch failed")
        }
    }
    private func restoreAfterHelperFailure(helper: URL) {
        let cleanup = Process()
        cleanup.executableURL = helper
        cleanup.arguments = ["--restore"]
        cleanup.standardOutput = FileHandle.nullDevice
        cleanup.standardError = FileHandle.nullDevice
        cleanup.terminationHandler = { [weak self] child in
            Task { @MainActor in
                guard let self else { return }
                self.recovery = nil
                if child.terminationStatus == 0 { UserDefaults.standard.set(false, forKey: "power.lidLeaseDirty") }
                if child.terminationStatus != 0 {
                    self.statusText = "Normal lid sleep could not be restored. Restart your Mac before leaving it unattended."
                }
                writeProbeLog("[power] lid recovery status=\(child.terminationStatus)")
            }
        }
        do { recovery = cleanup; try cleanup.run() }
        catch {
            recovery = nil
            statusText = "Normal lid sleep could not be restored. Restart your Mac before leaving it unattended."
        }
    }

}
