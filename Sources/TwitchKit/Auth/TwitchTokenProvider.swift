import Foundation
import os

private let tokenProviderLogger = Logger(subsystem: "com.twitchkit", category: "token-provider")

/// Provides access tokens for authenticated Twitch API requests.
public protocol TwitchAccessTokenProvider: Sendable {
    /// Returns a usable access token or throws if no token is available.
    func accessToken() async throws -> String

    /// Refreshes the current token when a refresh token is available.
    func refreshIfNeeded() async throws

    /// Refreshes the token after Twitch rejected `rejectedAccessToken`,
    /// unless the provider has already replaced that token.
    ///
    /// When several requests fail with the same expired token, only the
    /// first needs a refresh; the rest should retry with the token it
    /// produced. The default implementation calls ``refreshIfNeeded()``.
    func refreshIfNeeded(rejectedAccessToken: String) async throws
}

extension TwitchAccessTokenProvider {
    public func refreshIfNeeded(rejectedAccessToken: String) async throws {
        try await refreshIfNeeded()
    }
}

/// Loads, stores, validates, and refreshes OAuth tokens.
public actor TwitchTokenProvider: TwitchAccessTokenProvider {
    private let oauthClient: TwitchOAuthClient
    private let tokenStore: any TwitchTokenStore

    private var tokenRevision: UInt64 = 0
    private var cachedToken: OAuthToken?
    private var hasLoadedStoredToken = false

    public init(oauthClient: TwitchOAuthClient, tokenStore: any TwitchTokenStore) {
        self.oauthClient = oauthClient
        self.tokenStore = tokenStore
    }

    /// Returns whether a token is available locally.
    public func isAuthenticated() async -> Bool {
        (try? await currentToken()) != nil
    }

    /// Returns the current token, loading it from storage if necessary.
    public func token() async throws -> OAuthToken {
        guard let token = try await currentToken() else {
            throw HelixError.notAuthenticated
        }
        return token
    }

    public func accessToken() async throws -> String {
        let token = try await token()
        let revision = tokenRevision

        // Proactive refresh: renew a token that is expired (or expires
        // within the next minute) before handing it out, instead of letting
        // the request fail with a 401 first. Without a refresh token the
        // stale value is returned as-is — the 401 surfaces downstream.
        guard token.isExpired(within: 60), token.refreshToken != nil else {
            return token.accessToken
        }

        do {
            try await refreshIfNeeded()
        } catch {
            // Error rule: a definitive rejection means performRefresh()
            // already logged out — the session is dead and the stale access
            // token is unusable, so propagate. If a concurrent logout or
            // login changed the token revision while refreshing, never hand
            // back the superseded token — re-read current state instead.
            if Self.isDefinitiveRefreshRejection(error) {
                throw error
            }
            if tokenRevision != revision {
                return try await self.token().accessToken
            }
            return token.accessToken
        }
        return try await self.token().accessToken
    }

    /// Serializes storage writes and deletes (`setToken`, `logout`, and
    /// `performRefresh`'s persistence step) in FIFO order so concurrent calls
    /// can never reorder storage operations, delete a newer login, or let a
    /// stale refresh defeat an in-flight `setToken`.
    private var isStorageMutationActive = false
    private var storageMutationWaiters: [CheckedContinuation<Void, Never>] = []

    private func withSerializedStorage<T>(_ operation: () async throws -> T) async throws -> T {
        if isStorageMutationActive {
            await withCheckedContinuation { continuation in
                storageMutationWaiters.append(continuation)
            }
        } else {
            isStorageMutationActive = true
        }
        defer {
            if !storageMutationWaiters.isEmpty {
                let next = storageMutationWaiters.removeFirst()
                next.resume()
            } else {
                isStorageMutationActive = false
            }
        }
        return try await operation()
    }

    /// Stores an externally obtained token, stamping `obtainedAt` with the
    /// current time when the caller didn't provide one so expiry can be
    /// computed later.
    public func setToken(_ token: OAuthToken) async throws {
        let stamped = Self.stampObtainedAt(on: token)
        try await withSerializedStorage {
            // Persist before mutating in-memory state, revision, or in-flight
            // refresh so a failed save leaves the existing session and any
            // concurrent refresh completely intact.
            try await tokenStore.saveToken(stamped)
            tokenRevision &+= 1
            inFlightRefresh = nil
            cachedToken = stamped
            hasLoadedStoredToken = true
        }
    }

    private static func stampObtainedAt(on token: OAuthToken) -> OAuthToken {
        guard token.obtainedAt == nil else { return token }
        return OAuthToken(
            accessToken: token.accessToken,
            refreshToken: token.refreshToken,
            expiresIn: token.expiresIn,
            scope: token.scope,
            tokenType: token.tokenType,
            idToken: token.idToken,
            obtainedAt: .now
        )
    }

    /// The in-flight refresh attempt, if any. Actors are reentrant, so two
    /// tasks calling refreshIfNeeded() concurrently would both suspend at
    /// the network call and race with the same refresh token — and Twitch
    /// rotates refresh tokens on use, so the loser would clobber the fresh
    /// token and kill the session. Concurrent callers await this task and
    /// share its outcome instead of issuing a second refresh.
    private var inFlightRefresh: Task<Void, any Error>?
    /// Any refresh started at a revision strictly less than this watermark was
    /// superseded by `logout(revokingToken: true)` and revokes its newly minted
    /// token once Twitch responds, without blocking `logout()`.
    private var revokeSupersededBeforeRevision: UInt64 = 0

    public func refreshIfNeeded() async throws {
        // Coalesce concurrent callers onto the in-flight attempt: they
        // succeed together or fail with the same underlying error.
        if let inFlightRefresh {
            try await inFlightRefresh.value
            return
        }

        // Unstructured Task (inheriting this actor's isolation) so the
        // attempt's lifetime is owned by the provider, not the first
        // caller — a cancelled initiator must not tear the refresh out
        // from under the coalesced waiters.
        let attempt = Task<Void, any Error> {
            try await performRefresh()
        }
        inFlightRefresh = attempt
        defer {
            if inFlightRefresh == attempt {
                inFlightRefresh = nil
            }
        }
        try await attempt.value
    }

    public func refreshIfNeeded(rejectedAccessToken: String) async throws {
        // A refresh already in flight will replace the rejected token: share it.
        if let inFlightRefresh {
            try await inFlightRefresh.value
            return
        }
        // The rejected token was already replaced (another request refreshed
        // it after this one was sent). Refreshing again would rotate the
        // refresh token for nothing; the caller retries with the current one.
        if let current = try await currentToken(), current.accessToken != rejectedAccessToken {
            return
        }
        // Re-check after awaiting currentToken(): another caller may have
        // started or completed a refresh while we loaded from storage.
        if let inFlightRefresh {
            try await inFlightRefresh.value
            return
        }
        if let current = cachedToken, current.accessToken != rejectedAccessToken {
            return
        }
        try await refreshIfNeeded()
    }

    private func performRefresh() async throws {
        // Read the refresh token here, inside the attempt, so it reflects
        // the token that is current at the moment the network call is made.
        let token = try await token()
        guard let refreshToken = token.refreshToken else {
            tokenProviderLogger.warning("Token refresh requested but no refresh token is available")
            throw HelixError.unauthorized(nil)
        }

        let revision = tokenRevision
        do {
            let refreshedToken = try await oauthClient.refreshAccessToken(refreshToken: refreshToken)
            let stamped = Self.stampObtainedAt(on: refreshedToken)
            // Serialize persistence with `setToken` and `logout` so a stale
            // refresh can never overtake an account replacement or undo a logout.
            let shouldRevokeSuperseded = try await withSerializedStorage { () async throws -> Bool in
                guard tokenRevision == revision else {
                    return revision < revokeSupersededBeforeRevision
                }
                try await tokenStore.saveToken(stamped)
                tokenRevision &+= 1
                cachedToken = stamped
                hasLoadedStoredToken = true
                tokenProviderLogger.info("Token refresh succeeded")
                return false
            }
            if shouldRevokeSuperseded {
                do {
                    try await oauthClient.revokeToken(refreshedToken.accessToken)
                } catch {
                    tokenProviderLogger.warning("In-flight refreshed token revocation failed; the token stays valid until it expires: \(error.localizedDescription, privacy: .public)")
                }
            }
        } catch {
            // Only destroy the stored token when the OAuth server
            // DEFINITIVELY rejected the refresh. A network timeout, a
            // cancellation, a proxy/WAF non-JSON error page, or a 5xx from
            // the token endpoint says nothing about the refresh token's
            // validity — logging out on those would erase a perfectly
            // recoverable session over a blip, and the same refresh token
            // remains usable on the next attempt.
            if tokenRevision == revision, Self.isDefinitiveRefreshRejection(error) {
                tokenProviderLogger.warning("Token refresh rejected by OAuth server; logging out")
                // Twitch already rejected this session; nothing to revoke.
                try await logout(revokingToken: false)
            }
            throw error
        }
    }

    /// Whether a refresh failure proves the session is dead, so the stored
    /// token should be destroyed. Only a structured client-error rejection from
    /// Twitch's token endpoint qualifies: `HelixError.oauth` with a parsed
    /// OAuth JSON error body and a 400/401/403 (or omitted) status (e.g.
    /// `invalid_grant` for a revoked or already-rotated refresh token).
    /// Unparseable fallback bodies (such as HTML 403 pages from a captive
    /// portal or WAF), 5xx responses, transport errors, and cancellation are
    /// treated as transient: rethrow and leave the store alone.
    private static func isDefinitiveRefreshRejection(_ error: any Error) -> Bool {
        guard let helixError = error as? HelixError else {
            return false
        }
        switch helixError {
        case .unauthorized:
            return true
        case .oauth(let oauthError):
            guard !oauthError.isFallbackResponse else { return false }
            guard let status = oauthError.status else { return true }
            return status == 400 || status == 401 || status == 403
        default:
            return false
        }
    }

    /// Validates the current token with Twitch, refreshing it if Twitch
    /// reports it as invalid.
    ///
    /// Twitch requires apps to validate tokens when they start and hourly
    /// after that; ``validations(every:)`` does both.
    ///
    /// - Returns: What Twitch reports about the current token (after a
    ///   refresh, if one was needed), or `nil` when there's no token.
    /// - Throws: The refresh error when Twitch rejected the token and it
    ///   couldn't be refreshed, or the network or server error that stopped
    ///   validation.
    @discardableResult
    public func validateToken() async throws -> TwitchTokenInfo? {
        switch try await validateCurrentToken() {
        case .valid(let info):
            return info
        case .signedOut:
            return nil
        case .invalid(let error), .failed(let error):
            throw error
        }
    }

    /// Validates the token now and then every `interval`, yielding each
    /// outcome, for as long as the stream is iterated.
    ///
    /// Twitch requires apps to validate tokens when they start and hourly
    /// after that, and to stop using a token it rejects. A rejected token is
    /// refreshed when possible; ``TokenValidationResult/invalid(_:)`` means
    /// it couldn't be, and the user needs to sign in again.
    ///
    /// ```swift
    /// .task {
    ///     for await result in twitch.auth.validations() {
    ///         if case .invalid = result { showSignIn() }
    ///     }
    /// }
    /// ```
    ///
    /// - Parameter interval: Time between validations. Defaults to an hour.
    public nonisolated func validations(every interval: Duration = .seconds(3_600)) -> AsyncStream<TokenValidationResult> {
        let effectiveInterval = interval > .zero ? interval : .milliseconds(1)
        return AsyncStream { continuation in
            let task = Task { [weak self] in
                var isFirst = true
                while !Task.isCancelled {
                    if !isFirst {
                        do {
                            try await Task.sleep(for: effectiveInterval)
                        } catch {
                            break
                        }
                    }
                    isFirst = false
                    // Re-acquired each round, so a provider nobody else holds
                    // isn't kept alive while the loop sleeps.
                    guard let provider = self else { break }
                    let result: TokenValidationResult
                    do {
                        result = try await provider.validateCurrentToken()
                    } catch {
                        result = .failed(error)
                    }
                    continuation.yield(result)
                }
                continuation.finish()
            }
            continuation.onTermination = { _ in task.cancel() }
        }
    }

    /// Validates the current token, refreshing it once if Twitch rejects it.
    /// Throws only when validation couldn't reach a verdict.
    private func validateCurrentToken(attempt: Int = 0) async throws -> TokenValidationResult {
        guard let token = try await currentToken() else {
            tokenProviderLogger.info("No token to validate")
            return .signedOut
        }

        let revision = tokenRevision
        let info = try await oauthClient.validate(token.accessToken)
        // A login, logout or refresh during the request: validate what's current.
        if tokenRevision != revision {
            guard attempt < 4 else { return try await currentToken() == nil ? .signedOut : .invalid(HelixError.unauthorized(nil)) }
            return try await validateCurrentToken(attempt: attempt + 1)
        }
        if let info {
            return try await verifiedResult(for: info, revision: revision)
        }

        tokenProviderLogger.warning("Token validation failed; attempting refresh")
        do {
            try await refreshIfNeeded(rejectedAccessToken: token.accessToken)
        } catch HelixError.notAuthenticated {
            // Concurrent logout signed the user out while we attempted refresh.
            return .signedOut
        } catch let error where Self.isDefinitiveRefreshRejection(error) {
            // Twitch requires apps to stop using a token it rejects. A
            // rejected refresh already logged out; without a refresh token
            // nothing did, so forget the token here (locally: Twitch already
            // considers it invalid), unless it was replaced meanwhile.
            if tokenRevision == revision {
                do {
                    try await logout(revokingToken: false)
                } catch {
                    tokenProviderLogger.warning("Couldn't delete the rejected token from storage: \(error.localizedDescription, privacy: .public)")
                }
            }
            return .invalid(error)
        }
        guard let refreshed = try await currentToken() else { return .signedOut }
        let postRefreshRevision = tokenRevision
        let refreshedInfo = try await oauthClient.validate(refreshed.accessToken)
        if tokenRevision != postRefreshRevision {
            guard attempt < 4 else { return try await currentToken() == nil ? .signedOut : .invalid(HelixError.unauthorized(nil)) }
            return try await validateCurrentToken(attempt: attempt + 1)
        }
        guard let refreshedInfo else {
            // Twitch rejected the freshly refreshed token too: forget it so we
            // don't keep serving an invalid token.
            do {
                try await logout(revokingToken: false)
            } catch {
                tokenProviderLogger.warning("Couldn't delete the rejected refreshed token from storage: \(error.localizedDescription, privacy: .public)")
            }
            return .invalid(HelixError.unauthorized(nil))
        }
        return try await verifiedResult(for: refreshedInfo, revision: postRefreshRevision)
    }

    /// A valid token issued to another client ID (for example one injected into an
    /// implicit-flow callback) must not be used: forget it locally and report it.
    private func verifiedResult(for info: TwitchTokenInfo, revision: UInt64) async throws -> TokenValidationResult {
        do {
            try oauthClient.verifyClientID(of: info)
            return .valid(info)
        } catch {
            tokenProviderLogger.error("Token was issued to a different client ID; discarding it")
            if tokenRevision == revision {
                do {
                    try await logout(revokingToken: false)
                } catch {
                    tokenProviderLogger.warning("Couldn't delete the mismatched token from storage: \(error.localizedDescription, privacy: .public)")
                }
            }
            return .invalid(error)
        }
    }

    /// Signs out: deletes the current token from memory and storage, then
    /// asks Twitch to revoke it.
    ///
    /// The token is removed locally first, so signing out works offline.
    /// Revocation is best effort: a failure (no network, a Twitch outage) is
    /// logged rather than thrown, and the token stays valid on Twitch until
    /// it expires. Call ``TwitchOAuthClient/revokeToken(_:)`` yourself when
    /// you need to know revocation succeeded.
    ///
    /// - Parameter revokingToken: Whether to revoke the access token on
    ///   Twitch. Pass `false` to only forget it locally.
    public func logout(revokingToken: Bool = true) async throws {
        // Detach any in-flight refresh immediately so a subsequent sign-in
        // never coalesces onto the signed-out session's refresh.
        inFlightRefresh = nil

        let (tokenToRevoke, deleteError): (OAuthToken?, (any Error)?) = try await withSerializedStorage {
            let loadedToken: OAuthToken?
            if revokingToken, cachedToken == nil, !hasLoadedStoredToken {
                loadedToken = try? await tokenStore.loadToken()
            } else {
                loadedToken = nil
            }
            let tokenToRevoke = revokingToken ? (cachedToken ?? loadedToken) : nil
            tokenRevision &+= 1
            if revokingToken {
                revokeSupersededBeforeRevision = tokenRevision
            }
            inFlightRefresh = nil
            cachedToken = nil
            hasLoadedStoredToken = true
            var deleteError: (any Error)?
            do {
                try await tokenStore.deleteToken()
            } catch {
                deleteError = error
            }
            return (tokenToRevoke, deleteError)
        }

        // Still attempt best-effort revocation on Twitch even if local storage
        // deletion failed (e.g. device locked with errSecInteractionNotAllowed),
        // then surface the deletion error to the caller.
        if let tokenToRevoke {
            do {
                try await oauthClient.revokeToken(tokenToRevoke.accessToken)
            } catch {
                tokenProviderLogger.warning("Token revocation failed; the token stays valid until it expires: \(error.localizedDescription, privacy: .public)")
            }
        }
        if let deleteError {
            throw deleteError
        }
    }

    private func currentToken() async throws -> OAuthToken? {
        if let cachedToken {
            return cachedToken
        }

        guard !hasLoadedStoredToken else {
            return nil
        }

        let revision = tokenRevision
        let storedToken = try await tokenStore.loadToken()
        guard tokenRevision == revision else { return cachedToken }
        cachedToken = storedToken
        // Only latch a SUCCESSFUL load. A nil read is not proof of
        // "signed out": Keychain-backed stores can transiently report
        // protected items as missing (errSecItemNotFound) during early
        // launch / prewarming after a reboot, before first unlock.
        // Latching that nil would poison this provider for its entire
        // lifetime — every later call short-circuiting to
        // `.notAuthenticated` while a perfectly good token sits in the
        // store. Leaving the flag false means signed-out providers pay
        // one store read per call, which is negligible; transient misses
        // self-heal on the next read. (`logout()` still latches — an
        // explicit sign-out must not resurrect a token the store failed
        // to delete.)
        hasLoadedStoredToken = storedToken != nil
        return storedToken
    }
}
