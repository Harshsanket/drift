// SPDX-License-Identifier: GPL-3.0-only
import Foundation
import Observation

/// Configuration shared by the external search client and Settings.
struct ExternalSearchConfiguration: Sendable, Equatable {
    var baseURL: String
    var apiKey: String

    var isConfigured: Bool {
        validatedBaseURL != nil && !apiKey.isEmpty
    }

    var normalizedBaseURL: String {
        var value = baseURL.trimmingCharacters(in: .whitespacesAndNewlines)
        while value.hasSuffix("/") { value.removeLast() }
        return value
    }

    var validatedBaseURL: URL? {
        guard let components = URLComponents(string: normalizedBaseURL),
              let scheme = components.scheme?.lowercased(), ["http", "https"].contains(scheme),
              let host = components.host, !host.isEmpty,
              components.user == nil, components.password == nil
        else { return nil }
        return components.url
    }

    /// Heuristic only: the client falls back to the other provider on a 404.
    var providerHint: String {
        let lower = normalizedBaseURL.lowercased()
        if lower.contains("prowlarr") || lower.contains(":9696") { return "Prowlarr" }
        return "Jackett"
    }
}

@MainActor
@Observable
final class ExternalSearchSettings {
    static let shared = ExternalSearchSettings()

    enum SaveError: LocalizedError {
        case invalidURL, missingKey, credentialStore

        var errorDescription: String? {
            switch self {
            case .invalidURL: "Enter a valid HTTP or HTTPS provider URL."
            case .missingKey: "Enter the provider’s API key."
            case .credentialStore: "Couldn’t save the API key to the encrypted vault. Your saved connection was kept."
            }
        }
    }

    private(set) var baseURL: String
    private(set) var apiKey: String
    private let defaults: UserDefaults
    private let writeKey: (String) -> Bool

    private static let baseKey = "externalSearch.baseURL"
    private static let keychainAccount = "externalSearch.apiKey"

    private convenience init() {
        self.init(
            defaults: .standard,
            apiKey: Keychain.password(account: Self.keychainAccount) ?? "",
            writeKey: { Keychain.setPassword($0, account: Self.keychainAccount) == 0 }
        )
    }

    init(defaults: UserDefaults, apiKey: String, writeKey: @escaping (String) -> Bool) {
        self.defaults = defaults
        self.apiKey = apiKey
        self.writeKey = writeKey
        baseURL = defaults.string(forKey: Self.baseKey) ?? ""
    }

    var configuration: ExternalSearchConfiguration {
        ExternalSearchConfiguration(baseURL: baseURL, apiKey: apiKey)
    }

    var isConfigured: Bool { configuration.isConfigured }

    func save(baseURL: String, apiKey: String) throws {
        let draft = ExternalSearchConfiguration(
            baseURL: baseURL,
            apiKey: apiKey.trimmingCharacters(in: .whitespacesAndNewlines)
        )
        guard draft.validatedBaseURL != nil else { throw SaveError.invalidURL }
        let key = draft.apiKey.isEmpty ? self.apiKey : draft.apiKey
        guard !key.isEmpty else { throw SaveError.missingKey }
        if key != self.apiKey {
            guard writeKey(key) else { throw SaveError.credentialStore }
            self.apiKey = key
        }
        self.baseURL = draft.normalizedBaseURL
        defaults.set(self.baseURL, forKey: Self.baseKey)
    }
}
