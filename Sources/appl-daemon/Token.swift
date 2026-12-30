import Foundation

// MARK: - Access token

/// The bearer token clients must send. It is generated once and kept in the
/// app's preferences, so it survives rebuilds and updates unchanged.
enum AccessToken {
    /// Where the value in use came from. Only `.stored` can be copied from
    /// Settings, but every source can be shown.
    enum Source: Equatable {
        case flag
        case environment
        case dotEnv
        case stored
    }

    struct Resolved: Equatable {
        let value: String
        let source: Source
    }

    static let storageKey = "server.token"

    /// First non-empty source wins: --token, then APPL_TOKEN in the
    /// environment, then .env, then the token saved in the app's preferences.
    /// If none is set, a new token is generated and saved, so the value stays
    /// the same from then on.
    static func resolve(flag: String?) -> Resolved {
        let overrides: [(String?, Source)] = [
            (flag, .flag),
            (ProcessInfo.processInfo.environment["APPL_TOKEN"], .environment),
            (dotEnvValue("APPL_TOKEN"), .dotEnv),
        ]
        for (value, source) in overrides {
            if let value, !value.isEmpty { return Resolved(value: value, source: source) }
        }
        if let saved = appPreferences.string(forKey: storageKey), !saved.isEmpty {
            return Resolved(value: saved, source: .stored)
        }
        let fresh = generate()
        appPreferences.set(fresh, forKey: storageKey)
        return Resolved(value: fresh, source: .stored)
    }

    /// The stored token, or nil if none has been saved yet. Never generates.
    static var stored: String? {
        guard let saved = appPreferences.string(forKey: storageKey), !saved.isEmpty else { return nil }
        return saved
    }

    /// 24 random bytes as hex, the same format as `openssl rand -hex 24`.
    private static func generate() -> String {
        (0..<24).map { _ in String(format: "%02x", UInt8.random(in: .min ... .max)) }.joined()
    }
}
