import Foundation

/// Stores OAuth tokens for a Twitch client.
public protocol TwitchTokenStore: Sendable {
    /// Loads the currently stored token, if one exists.
    func loadToken() async throws -> OAuthToken?

    /// Saves the current OAuth token.
    func saveToken(_ token: OAuthToken) async throws

    /// Deletes any stored OAuth token.
    func deleteToken() async throws
}

/// A Keychain-backed token store for Apple platforms.
///
/// Tokens are stored as generic passwords with
/// `kSecAttrAccessibleAfterFirstUnlockThisDeviceOnly`: readable by
/// background work after the first unlock, never synced to iCloud Keychain
/// or restored onto another device. Before the first unlock after a reboot,
/// loads and saves throw a ``KeychainError`` whose
/// ``KeychainError/isInteractionNotAllowed`` is `true`.
public actor KeychainTokenStore: TwitchTokenStore {
    private let tokenKey: String
    /// Legacy account key from pre-0.5.1 builds where non-nil namespaces
    /// weren't separated from `nil`. Checked on load and delete so existing
    /// namespaced logins migrate smoothly, except for `"default"` which
    /// previously collided with `namespace: nil`.
    private let legacyTokenKey: String?
    private let accessGroup: String?

    /// Creates a Keychain token store scoped to a Twitch app and optional account namespace.
    ///
    /// - Parameters:
    ///   - clientID: Your Twitch client ID.
    ///   - namespace: Separates tokens for several accounts. Distinct from
    ///     `nil` even when set to `"default"`.
    ///   - accessGroup: A Keychain access group (from your app's
    ///     `keychain-access-groups` entitlement) to share the token with
    ///     extensions or other apps from your team. `nil` writes to the app's
    ///     default group; note that Apple Keychain queries without an explicit
    ///     `kSecAttrAccessGroup` match items across all of the app's entitled
    ///     groups, so if your app mixes a default store and a shared-group
    ///     store for the same `clientID`, give them distinct `namespace`
    ///     values or pass explicit access groups for both.
    public init(clientID: String, namespace: String? = nil, accessGroup: String? = nil) {
        self.tokenKey = Self.accountKey(clientID: clientID, namespace: namespace)
        // Migrate existing pre-0.5.1 namespaced items (including dotted ones
        // such as `"user.123"`). Only `"default"` is excluded because it
        // previously shared the exact account key used by `namespace: nil`.
        if let namespace, namespace != "default" {
            self.legacyTokenKey = "com.twitchkit.\(clientID).\(namespace).oauthToken"
        } else {
            self.legacyTokenKey = nil
        }
        self.accessGroup = accessGroup
    }

    static func accountKey(clientID: String, namespace: String?) -> String {
        let safeClientID = encodeKeyComponent(clientID)
        guard let namespace else {
            return "com.twitchkit.\(safeClientID).default.oauthToken"
        }
        return "com.twitchkit.\(safeClientID).namespace.\(encodeKeyComponent(namespace)).oauthToken"
    }

    private static func encodeKeyComponent(_ component: String) -> String {
        var allowed = CharacterSet.alphanumerics
        allowed.insert(charactersIn: "-_")
        return component.addingPercentEncoding(withAllowedCharacters: allowed) ?? component
    }

    public func loadToken() async throws -> OAuthToken? {
        if let data = try KeychainStore.load(key: tokenKey, accessGroup: accessGroup) {
            return try JSONDecoder.twitch().decode(OAuthToken.self, from: data)
        }
        if let legacyTokenKey, let data = try KeychainStore.load(key: legacyTokenKey, accessGroup: accessGroup) {
            let token = try JSONDecoder.twitch().decode(OAuthToken.self, from: data)
            // Migrate onto the unambiguous key; only remove the legacy copy
            // after the new-key save succeeds so a failed save never drops the
            // only persisted token.
            if (try? KeychainStore.save(key: tokenKey, data: data, accessGroup: accessGroup)) != nil {
                try? KeychainStore.delete(key: legacyTokenKey, accessGroup: accessGroup)
            }
            return token
        }
        return nil
    }

    public func saveToken(_ token: OAuthToken) async throws {
        let data = try JSONEncoder.twitch().encode(token)
        try KeychainStore.save(key: tokenKey, data: data, accessGroup: accessGroup)
    }

    public func deleteToken() async throws {
        var firstError: (any Error)?
        do {
            try KeychainStore.delete(key: tokenKey, accessGroup: accessGroup)
        } catch {
            firstError = error
        }
        if let legacyTokenKey {
            do {
                try KeychainStore.delete(key: legacyTokenKey, accessGroup: accessGroup)
            } catch {
                firstError = firstError ?? error
            }
        }
        if let firstError {
            throw firstError
        }
    }
}

/// An in-memory token store useful for tests, previews, and backend-owned OAuth.
public actor InMemoryTokenStore: TwitchTokenStore {
    private var token: OAuthToken?

    public init(token: OAuthToken? = nil) {
        self.token = token
    }

    public func loadToken() async throws -> OAuthToken? {
        token
    }

    public func saveToken(_ token: OAuthToken) async throws {
        self.token = token
    }

    public func deleteToken() async throws {
        token = nil
    }
}
