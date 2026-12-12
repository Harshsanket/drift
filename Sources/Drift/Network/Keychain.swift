// SPDX-License-Identifier: GPL-3.0-only
import CryptoKit
import Foundation
import IOKit
import Security

/// Encrypted local secret store backed by `~/Library/Application Support/Drift/`.
/// Uses AES-GCM with `0600` file permissions so ad-hoc dev and release builds
/// never trigger macOS legacy Keychain ACL prompts.
enum Keychain {
    private static let lock = NSLock()

    static func setPassword(_ password: String, account: String) -> OSStatus {
        lock.withLock {
            var map = loadVaultLocked() ?? [:]
            map[account] = password
            return saveVaultLocked(map) ? errSecSuccess : errSecIO
        }
    }

    static func deletePassword(account: String) {
        lock.withLock {
            guard var map = loadVaultLocked(), map.removeValue(forKey: account) != nil else { return }
            _ = saveVaultLocked(map)
        }
    }

    static func password(account: String) -> String? {
        lock.withLock {
            loadVaultLocked()?[account]
        }
    }

    // MARK: - Encrypted Vault

    private static var supportDirectory: URL {
        let base = FileManager.default.urls(for: .applicationSupportDirectory, in: .userDomainMask).first
            ?? FileManager.default.homeDirectoryForCurrentUser.appendingPathComponent("Library/Application Support", isDirectory: true)
        return base.appendingPathComponent("Drift", isDirectory: true)
    }

    private static var vaultURL: URL {
        supportDirectory.appendingPathComponent("secrets.vault", isDirectory: false)
    }

    private static var seedURL: URL {
        supportDirectory.appendingPathComponent(".vault-key", isDirectory: false)
    }

    private static func ensureDirectoryLocked() -> Bool {
        let dir = supportDirectory
        do {
            try FileManager.default.createDirectory(
                at: dir,
                withIntermediateDirectories: true,
                attributes: [.posixPermissions: 0o700]
            )
            return true
        } catch {
            writeProbeLog("[vault] mkdir failed: \(error.localizedDescription)")
            return false
        }
    }

    private static func symmetricKeyLocked() -> SymmetricKey? {
        guard ensureDirectoryLocked() else { return nil }
        let fm = FileManager.default
        let seed: Data
        if let existing = try? Data(contentsOf: seedURL), existing.count == 32 {
            seed = existing
        } else {
            var bytes = [UInt8](repeating: 0, count: 32)
            guard SecRandomCopyBytes(kSecRandomDefault, bytes.count, &bytes) == errSecSuccess else {
                return nil
            }
            seed = Data(bytes)
            do {
                try seed.write(to: seedURL, options: .atomic)
                try fm.setAttributes([.posixPermissions: 0o600], ofItemAtPath: seedURL.path)
            } catch {
                writeProbeLog("[vault] seed write failed: \(error.localizedDescription)")
                return nil
            }
        }

        let context = "\(machineUUID())|\(getuid())|com.drift.vault.v1"
        return HKDF<SHA256>.deriveKey(
            inputKeyMaterial: SymmetricKey(data: seed),
            salt: Data("drift-secrets-salt".utf8),
            info: Data(context.utf8),
            outputByteCount: 32
        )
    }

    private static func loadVaultLocked() -> [String: String]? {
        guard FileManager.default.fileExists(atPath: vaultURL.path),
              let combined = try? Data(contentsOf: vaultURL),
              let key = symmetricKeyLocked(),
              let box = try? AES.GCM.SealedBox(combined: combined),
              let plaintext = try? AES.GCM.open(box, using: key),
              let decoded = try? JSONDecoder().decode([String: String].self, from: plaintext) else {
            return nil
        }
        return decoded
    }

    private static func saveVaultLocked(_ map: [String: String]) -> Bool {
        guard let key = symmetricKeyLocked(),
              let plaintext = try? JSONEncoder().encode(map),
              let sealed = try? AES.GCM.seal(plaintext, using: key),
              let combined = sealed.combined else {
            return false
        }
        do {
            try combined.write(to: vaultURL, options: .atomic)
            try FileManager.default.setAttributes([.posixPermissions: 0o600], ofItemAtPath: vaultURL.path)
            return true
        } catch {
            writeProbeLog("[vault] write failed: \(error.localizedDescription)")
            return false
        }
    }

    private static func machineUUID() -> String {
        let service = IOServiceGetMatchingService(kIOMainPortDefault, IOServiceMatching("IOPlatformExpertDevice"))
        guard service != 0 else { return "local" }
        defer { IOObjectRelease(service) }
        let prop = IORegistryEntryCreateCFProperty(service, "IOPlatformUUID" as CFString, kCFAllocatorDefault, 0)
        return (prop?.takeRetainedValue() as? String) ?? "local"
    }
}
