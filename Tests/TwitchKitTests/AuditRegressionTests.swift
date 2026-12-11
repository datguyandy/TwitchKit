import CryptoKit
import Foundation
import Security
import XCTest
@testable import TwitchKit

/// Regression tests covering the December 2026 full-codebase audit fixes:
/// auth/security races, webhook validation, Keychain semantics, EventSub &
/// ChatRoom concurrency races, Helix endpoint/model wire fidelity, and
/// client-side validations.
final class AuditRegressionTests: XCTestCase {

    // MARK: - Auth & Security

    func test_logoutDetachesInFlightRefreshAndRevokesSupersededMintedToken() async throws {
        let gate = ResponseGate()
        let transport = MockHTTPClient(responses: [
            // 1. User 1's refresh (held at gate)
            .gatedJSON(gate: gate, statusCode: 200, body: #"{"access_token":"minted-after-logout","refresh_token":"r2","expires_in":3600}"#),
            // 2. logout() revokes User 1's original token
            .json(statusCode: 200, body: ""),
            // 3. User 2's refresh runs independently (must NOT coalesce onto User 1's refresh)
            .json(statusCode: 200, body: #"{"access_token":"user2-refreshed","refresh_token":"u2-r2","expires_in":3600}"#),
            // 4. Superseded refresh revokes its newly minted token once the gate opens
            .json(statusCode: 200, body: ""),
        ])
        let store = InMemoryTokenStore(token: OAuthToken(accessToken: "user1-old", refreshToken: "u1-r1"))
        let provider = TwitchTokenProvider(
            oauthClient: TwitchOAuthClient(clientID: "client", httpClient: transport),
            tokenStore: store
        )

        let user1Refresh = Task { try await provider.refreshIfNeeded() }
        try await waitUntil("User 1 refresh starts") {
            !(await transport.recordedRequests()).isEmpty
        }

        // Logout returns immediately without blocking on User 1's stalled refresh.
        try await provider.logout(revokingToken: true)

        // User 2 signs in and refreshes while User 1's refresh is still at the gate.
        try await provider.setToken(OAuthToken(accessToken: "user2-old", refreshToken: "u2-r1"))
        try await provider.refreshIfNeeded()
        let user2Token = try await provider.accessToken()
        XCTAssertEqual(user2Token, "user2-refreshed")

        // Now release User 1's stale refresh: it must NOT overwrite User 2's token,
        // and it must revoke `minted-after-logout` on Twitch.
        await gate.open()
        _ = await user1Refresh.result

        let stillUser2 = try await provider.accessToken()
        XCTAssertEqual(stillUser2, "user2-refreshed")
        let stored = try await store.loadToken()
        XCTAssertEqual(stored?.accessToken, "user2-refreshed")

        let requests = await transport.recordedRequests()
        let revokeBodies = requests
            .filter { $0.url?.path == "/oauth2/revoke" }
            .compactMap { $0.httpBody.flatMap { String(data: $0, encoding: .utf8) } }
        XCTAssertTrue(revokeBodies.contains { $0.contains("token=user1-old") }, "\(revokeBodies)")
        XCTAssertTrue(revokeBodies.contains { $0.contains("token=minted-after-logout") }, "\(revokeBodies)")
    }

    func test_validateCurrentTokenDoesNotWipeFreshLoginOnPostRefreshClientMismatch() async throws {
        let gate = ResponseGate()
        let transport = MockHTTPClient(responses: [
            // 1. Initial validate returns 401 -> triggers refresh
            .json(statusCode: 401, body: #"{"status":401,"message":"invalid access token"}"#),
            // 2. Refresh succeeds
            .json(statusCode: 200, body: #"{"access_token":"refreshed-bad-client","refresh_token":"r2","expires_in":3600}"#),
            // 3. Post-refresh validate returns another client_id (held at gate while User 2 logs in)
            .gatedJSON(gate: gate, statusCode: 200, body: #"{"client_id":"other-client","login":"attacker","user_id":"9","scopes":[],"expires_in":3600}"#),
            // 4. Re-validation after revision change validates User 2's valid token
            .json(statusCode: 200, body: #"{"client_id":"my-client","login":"user2","user_id":"2","scopes":["user:read:chat"],"expires_in":3600}"#),
        ])
        let store = InMemoryTokenStore(token: OAuthToken(accessToken: "old", refreshToken: "r1"))
        let provider = TwitchTokenProvider(
            oauthClient: TwitchOAuthClient(clientID: "my-client", httpClient: transport),
            tokenStore: store
        )

        let validateTask = Task { try await provider.validateToken() }
        // Wait until the 3rd request (post-refresh validate) is in flight.
        try await waitUntil("post-refresh validate starts") {
            (await transport.recordedRequests()).count >= 3
        }

        // User 2 signs in while post-refresh validation is in flight.
        try await provider.setToken(OAuthToken(accessToken: "user2-valid"))
        await gate.open()

        let info = try await validateTask.value
        XCTAssertEqual(info?.login, "user2")
        let stored = try await store.loadToken()
        XCTAssertEqual(stored?.accessToken, "user2-valid")
    }

    func test_validateCurrentTokenForgetsRefreshedTokenRejectedByTwitch() async throws {
        let transport = MockHTTPClient(responses: [
            .json(statusCode: 401, body: #"{"status":401,"message":"invalid access token"}"#),
            .json(statusCode: 200, body: #"{"access_token":"also-invalid","refresh_token":"r2","expires_in":3600}"#),
            .json(statusCode: 401, body: #"{"status":401,"message":"invalid access token"}"#),
        ])
        let store = InMemoryTokenStore(token: OAuthToken(accessToken: "old", refreshToken: "r1"))
        let provider = TwitchTokenProvider(
            oauthClient: TwitchOAuthClient(clientID: "my-client", httpClient: transport),
            tokenStore: store
        )

        do {
            try await provider.validateToken()
            XCTFail("Expected unauthorized")
        } catch HelixError.unauthorized {
            // Expected.
        }
        let stored = try await store.loadToken()
        XCTAssertNil(stored, "a refreshed token rejected by /validate must be forgotten")
        let authenticated = await provider.isAuthenticated()
        XCTAssertFalse(authenticated)
    }

    func test_accessTokenDoesNotReturnLoggedOutTokenWhenProactiveRefreshRacesLogout() async throws {
        let gate = ResponseGate()
        let transport = MockHTTPClient(responses: [
            // Proactive refresh fails with transient network error after logout.
            .gatedJSON(gate: gate, statusCode: 503, body: ""),
        ])
        let expired = OAuthToken(
            accessToken: "expiring-token",
            refreshToken: "r1",
            expiresIn: 10,
            obtainedAt: Date.now.addingTimeInterval(-3_600)
        )
        let store = InMemoryTokenStore(token: expired)
        let provider = TwitchTokenProvider(
            oauthClient: TwitchOAuthClient(clientID: "client", httpClient: transport),
            tokenStore: store
        )

        let accessTask = Task { try await provider.accessToken() }
        try await waitUntil("proactive refresh starts") {
            !(await transport.recordedRequests()).isEmpty
        }

        try await provider.logout(revokingToken: false)
        await gate.open()

        do {
            _ = try await accessTask.value
            XCTFail("Expected notAuthenticated after concurrent logout")
        } catch HelixError.notAuthenticated {
            // Expected.
        }
    }

    func test_nonJSON403FromProxyOrCaptivePortalDoesNotDestroySessionOnRefresh() async throws {
        let transport = MockHTTPClient(responses: [
            .json(statusCode: 403, body: "<html><body>Captive Portal Login Required</body></html>"),
        ])
        let store = InMemoryTokenStore(token: OAuthToken(accessToken: "old", refreshToken: "r1"))
        let provider = TwitchTokenProvider(
            oauthClient: TwitchOAuthClient(clientID: "client", httpClient: transport),
            tokenStore: store
        )

        do {
            try await provider.refreshIfNeeded()
            XCTFail("Expected oauth error")
        } catch HelixError.oauth(let oauthError) {
            XCTAssertEqual(oauthError.status, 403)
        }

        let stored = try await store.loadToken()
        XCTAssertEqual(stored?.refreshToken, "r1", "non-JSON proxy 403 must not wipe the stored refresh token")
    }

    func test_setTokenDoesNotMutateCacheWhenStoreSaveFails() async throws {
        let failingStore = FailingSaveTokenStore(initial: OAuthToken(accessToken: "original"))
        let provider = TwitchTokenProvider(
            oauthClient: TwitchOAuthClient(clientID: "client", httpClient: MockHTTPClient(responses: [])),
            tokenStore: failingStore
        )
        let initial = try await provider.accessToken()
        XCTAssertEqual(initial, "original")

        do {
            try await provider.setToken(OAuthToken(accessToken: "unsaved"))
            XCTFail("Expected saveFailed")
        } catch KeychainError.saveFailed(errSecInteractionNotAllowed) {
            // Expected.
        }

        let afterFailure = try await provider.accessToken()
        XCTAssertEqual(afterFailure, "original")
    }

    func test_concurrentRefreshDuringGatedSetTokenCannotDefeatAccountReplacement() async throws {
        let saveGate = ResponseGate()
        let store = GatedSaveTokenStore(
            initial: OAuthToken(accessToken: "old-user", refreshToken: "old-r1"),
            saveGate: saveGate
        )
        let transport = MockHTTPClient(responses: [
            .json(statusCode: 200, body: #"{"access_token":"old-user-refreshed","refresh_token":"old-r2","expires_in":3600}"#),
        ])
        let provider = TwitchTokenProvider(
            oauthClient: TwitchOAuthClient(clientID: "client", httpClient: transport),
            tokenStore: store
        )
        // Warm cache with old-user.
        let initialToken = try await provider.accessToken()
        XCTAssertEqual(initialToken, "old-user")

        // Start replacing with new-user; hold its storage write at saveGate.
        let setTask = Task { try await provider.setToken(OAuthToken(accessToken: "new-user")) }
        try await waitUntil("new-user save reaches store") {
            await store.pendingSaveCount == 1
        }

        // Start a concurrent refresh while setToken(new-user) is saving.
        let refreshTask = Task { try await provider.refreshIfNeeded() }
        try await waitUntil("old-user refresh hits network") {
            (await transport.recordedRequests()).count == 1
        }

        // Release saveGate: new-user finishes saving first, then stale refresh must be discarded.
        await saveGate.open()
        try await setTask.value
        _ = await refreshTask.result

        let cached = try await provider.accessToken()
        let persisted = try await store.loadToken()
        XCTAssertEqual(cached, "new-user", "stale refresh must not defeat account replacement in memory")
        XCTAssertEqual(persisted?.accessToken, "new-user", "stale refresh must not overwrite account replacement in storage")
    }

    func test_rapidBackToBackSetTokenCallsDoNotDeleteNewerLoginFromStorage() async throws {
        let saveGate = ResponseGate()
        let store = GatedSaveTokenStore(initial: nil, saveGate: saveGate, gateOnlyFirstSave: true)
        let provider = TwitchTokenProvider(
            oauthClient: TwitchOAuthClient(clientID: "client", httpClient: MockHTTPClient(responses: [])),
            tokenStore: store
        )

        let saveA = Task { try await provider.setToken(OAuthToken(accessToken: "user-A")) }
        try await waitUntil("user-A save reaches store") {
            await store.pendingSaveCount == 1
        }
        let saveB = Task { try await provider.setToken(OAuthToken(accessToken: "user-B")) }

        await saveGate.open()
        try await saveA.value
        try await saveB.value

        let cached = try await provider.accessToken()
        let persisted = try await store.loadToken()
        let deleteCount = await store.deleteCount
        XCTAssertEqual(cached, "user-B")
        XCTAssertEqual(persisted?.accessToken, "user-B")
        XCTAssertEqual(deleteCount, 0, "superseded save A must never delete newer login B")
    }

    func test_logoutStillRevokesTokenOnTwitchWhenStorageDeleteFails() async throws {
        let store = FailingDeleteTokenStore(initial: OAuthToken(accessToken: "to-revoke"))
        let transport = MockHTTPClient(responses: [.json(statusCode: 200, body: "")])
        let provider = TwitchTokenProvider(
            oauthClient: TwitchOAuthClient(clientID: "client", httpClient: transport),
            tokenStore: store
        )

        do {
            try await provider.logout(revokingToken: true)
            XCTFail("Expected deleteFailed")
        } catch KeychainError.deleteFailed(errSecInteractionNotAllowed) {
            // Expected.
        }

        let requests = await transport.recordedRequests()
        XCTAssertEqual(requests.map { $0.url?.path }, ["/oauth2/revoke"])
        let body = requests.first?.httpBody.flatMap { String(data: $0, encoding: .utf8) } ?? ""
        XCTAssertTrue(body.contains("token=to-revoke"), body)
    }

    func test_authenticateWithCallbackURLValidatesConfiguredNonDefaultRedirectURI() async throws {
        let transport = MockHTTPClient(responses: [
            .json(statusCode: 200, body: #"{"client_id":"cid","login":"u","user_id":"1","scopes":[],"expires_in":3600}"#),
        ])
        let auth = TwitchAuth(
            oauthClient: TwitchOAuthClient(
                clientID: "cid",
                redirectURI: "https://auth.example.com/twitch/callback",
                httpClient: transport
            ),
            tokenStore: InMemoryTokenStore()
        )

        // Wrong host is rejected automatically because a non-default redirectURI is configured.
        do {
            try await auth.authenticate(
                withCallbackURL: URL(string: "https://evil.example.com/twitch/callback#access_token=abc&state=s1")!,
                expectedState: "s1"
            )
            XCTFail("Expected invalidResponse for mismatched redirect URI")
        } catch HelixError.invalidResponse {}

        // Matching redirectURI succeeds.
        try await auth.authenticate(
            withCallbackURL: URL(string: "https://auth.example.com/twitch/callback#access_token=abc&state=s1")!,
            expectedState: "s1"
        )
    }

    func test_authenticateWithCallbackURLEnrichesImplicitTokenExpiryAndScopes() async throws {
        let transport = MockHTTPClient(responses: [
            .json(statusCode: 200, body: #"{"client_id":"client-id","login":"twitchdev","user_id":"1","scopes":["user:read:chat"],"expires_in":14400}"#),
        ])
        let store = InMemoryTokenStore()
        let auth = TwitchAuth(
            oauthClient: TwitchOAuthClient(clientID: "client-id", httpClient: transport),
            tokenStore: store
        )

        try await auth.authenticate(
            withCallbackURL: URL(string: "https://auth.example.com/cb#access_token=abc&id_token=jwt-secret&state=s1&token_type=bearer")!,
            expectedState: "s1"
        )

        let loaded = try await store.loadToken()
        let stored = try XCTUnwrap(loaded)
        XCTAssertEqual(stored.accessToken, "abc")
        XCTAssertEqual(stored.expiresIn, 14_400)
        XCTAssertNotNil(stored.expiresAt)
        XCTAssertEqual(stored.scope, ["user:read:chat"])
        XCTAssertEqual(stored.idToken, "jwt-secret")

        // Ensure idToken is redacted everywhere.
        var dumped = ""
        dump(stored, to: &dumped)
        for output in [String(describing: stored), String(reflecting: stored), dumped] {
            XCTAssertFalse(output.contains("jwt-secret"), output)
        }
    }

    func test_parseCallbackBlocksHybridFragmentInjectionQueryTokensDuplicatesAndWrongRedirectURI() throws {
        // Hybrid query code + fragment access_token (fragment-injection CSRF).
        let hybrid = URL(string: "https://app.example/cb?code=victim&state=expected#access_token=attacker")!
        XCTAssertThrowsError(try TwitchOAuthClient.parseCallback(hybrid, expectedState: "expected")) { error in
            guard case HelixError.invalidResponse = error else {
                return XCTFail("Expected invalidResponse, got \(error)")
            }
        }

        // Fragment token relying on query state (cross-component state mixing).
        let mixedState = URL(string: "https://app.example/cb?state=expected#access_token=attacker")!
        XCTAssertThrowsError(try TwitchOAuthClient.parseCallback(mixedState, expectedState: "expected")) { error in
            guard case HelixError.oauthStateMismatch = error else {
                return XCTFail("Expected oauthStateMismatch, got \(error)")
            }
        }

        // Access token in query string (RFC 6749 §4.2.2 forbids implicit token in query).
        let queryToken = URL(string: "https://app.example/cb?access_token=abc&state=expected")!
        XCTAssertThrowsError(try TwitchOAuthClient.parseCallback(queryToken, expectedState: "expected")) { error in
            guard case HelixError.invalidResponse = error else {
                return XCTFail("Expected invalidResponse, got \(error)")
            }
        }

        // Duplicate parameter names (RFC 6749 §3.1).
        let duplicateParam = URL(string: "https://app.example/cb?code=a&code=b&state=expected")!
        XCTAssertThrowsError(try TwitchOAuthClient.parseCallback(duplicateParam, expectedState: "expected")) { error in
            guard case HelixError.invalidResponse = error else {
                return XCTFail("Expected invalidResponse, got \(error)")
            }
        }

        // Redirect URI verification.
        let validCallback = URL(string: "https://auth.example.com/twitch/callback?code=ok&state=expected")!
        XCTAssertNoThrow(
            try TwitchOAuthClient.parseCallback(
                validCallback,
                expectedState: "expected",
                expectedRedirectURI: URL(string: "https://auth.example.com/twitch/callback")!
            )
        )
        XCTAssertThrowsError(
            try TwitchOAuthClient.parseCallback(
                validCallback,
                expectedState: "expected",
                expectedRedirectURI: URL(string: "https://other.example.com/twitch/callback")!
            )
        ) { error in
            guard case HelixError.invalidResponse = error else {
                return XCTFail("Expected invalidResponse, got \(error)")
            }
        }
    }

    func test_staticWebhookVerifierRejectsEmptyOrInvalidSecretsEmptyIDAndNegativeMaxAge() {
        let body = Data(#"{"challenge":"forged"}"#.utf8)
        let timestamp = "2024-01-01T00:00:00Z"
        let sent = Date(timeIntervalSince1970: 1_704_067_200)

        // Forge a valid HMAC-SHA256 using an empty secret "".
        var emptyHmac = HMAC<SHA256>(key: SymmetricKey(data: Data()))
        emptyHmac.update(data: Data("msg-1".utf8))
        emptyHmac.update(data: Data(timestamp.utf8))
        emptyHmac.update(data: body)
        let forgedHex = emptyHmac.finalize().map { String(format: "%02x", $0) }.joined()
        let forgedSig = "sha256=\(forgedHex)"

        XCTAssertFalse(
            EventSubWebhookVerifier.isSignatureValid(
                messageID: "msg-1",
                timestamp: timestamp,
                body: body,
                signature: forgedSig,
                secret: ""
            )
        )
        XCTAssertFalse(
            EventSubWebhookVerifier.isValid(
                messageID: "msg-1",
                timestamp: timestamp,
                body: body,
                signature: forgedSig,
                secret: "",
                now: sent
            )
        )

        // Reject empty messageID even with valid secret & matching HMAC.
        let validSecret = "valid-secret-1234"
        var emptyIDHmac = HMAC<SHA256>(key: SymmetricKey(data: Data(validSecret.utf8)))
        emptyIDHmac.update(data: Data(timestamp.utf8))
        emptyIDHmac.update(data: body)
        let emptyIDSig = "sha256=" + emptyIDHmac.finalize().map { String(format: "%02x", $0) }.joined()
        XCTAssertFalse(
            EventSubWebhookVerifier.isSignatureValid(
                messageID: "",
                timestamp: timestamp,
                body: body,
                signature: emptyIDSig,
                secret: validSecret
            )
        )

        // Negative maxAge must always be rejected.
        XCTAssertFalse(
            EventSubWebhookVerifier.isTimestampFresh(
                timestamp,
                maxAge: .seconds(-60),
                now: sent.addingTimeInterval(-120)
            )
        )
    }

    func test_keychainTokenStoreSeparatesNilAndDefaultNamespacesAndExposesDeleteError() {
        let nilKey = KeychainTokenStore.accountKey(clientID: "cid", namespace: nil)
        let defaultKey = KeychainTokenStore.accountKey(clientID: "cid", namespace: "default")
        let dottedKey1 = KeychainTokenStore.accountKey(clientID: "a.b", namespace: "c")
        let dottedKey2 = KeychainTokenStore.accountKey(clientID: "a", namespace: "b.c")
        XCTAssertNotEqual(nilKey, defaultKey)
        XCTAssertNotEqual(dottedKey1, dottedKey2)

        let deleteError = KeychainError.deleteFailed(errSecInteractionNotAllowed)
        XCTAssertEqual(deleteError.status, errSecInteractionNotAllowed)
        XCTAssertTrue(deleteError.isInteractionNotAllowed)
    }

    func test_twitchClientConfiguresRedirectURIAndExposesAppTokenProvider() {
        let client = TwitchClient(
            clientID: "cid",
            clientSecret: "csecret",
            redirectURI: "https://auth.example.com/cb",
            tokenStore: InMemoryTokenStore()
        )
        let authURL = client.auth.implicitGrantURL(scopes: [.userReadChat])
        XCTAssertTrue(authURL.absoluteString.contains("redirect_uri=https://auth.example.com/cb"), authURL.absoluteString)
        XCTAssertNotNil(client.appTokenProvider)
        XCTAssertNotNil(client.appAPI)
    }

    // MARK: - EventSub & ChatRoom Concurrency

    func test_disconnectDuringConnectCancelsInFlightConnectSoSubsequentConnectWorks() async throws {
        let resubscribeGate = ResponseGate()
        let transport = MockHTTPClient(responses: [
            // First subscribe on session-1
            .json(statusCode: 202, body: Self.subRecordJSON(id: "sub-1", sessionID: "s1")),
            // Resubscribe during connect #2 (held at gate while disconnect runs)
            .gatedJSON(gate: resubscribeGate, statusCode: 202, body: Self.subRecordJSON(id: "sub-2", sessionID: "s2")),
            // Resubscribe during connect #3 (must succeed on s3)
            .json(statusCode: 202, body: Self.subRecordJSON(id: "sub-3", sessionID: "s3")),
        ])
        let s1 = AuditFakeSocket()
        let s2 = AuditFakeSocket()
        let s3 = AuditFakeSocket()
        let factory = AuditSocketFactory(sockets: [s1, s2, s3])
        let client = makeEventSubClient(transport: transport, factory: factory)

        // Connect #1 and create a desired subscription.
        let c1 = Task { try await client.connect() }
        await s1.waitForResume()
        s1.push(Self.welcomeFrame(id: "w1", sessionID: "s1"))
        try await c1.value
        _ = try await client.subscribe(type: "channel.follow", version: "2", condition: ["broadcaster_user_id": "b"])
        await client.disconnect()

        // Connect #2 gets welcome and enters resubscribeAfterConnect (held at gate).
        let c2 = Task { try await client.connect() }
        await s2.waitForResume()
        s2.push(Self.welcomeFrame(id: "w2", sessionID: "s2"))
        try await waitUntil("resubscribe #2 starts") {
            (await transport.recordedRequests()).count >= 2
        }

        // Disconnect while c2 is inside resubscribeAfterConnect.
        await client.disconnect()
        await resubscribeGate.open()
        _ = await c2.result

        // Connect #3 must open s3 and actually connect, NOT coalesce onto c2 and return while disconnected.
        let c3 = Task { try await client.connect() }
        await s3.waitForResume()
        s3.push(Self.welcomeFrame(id: "w3", sessionID: "s3"))
        try await c3.value

        XCTAssertEqual(client.currentConnectionState, .connected)
        XCTAssertEqual(factory.createdCount, 3)
        await client.disconnect()
    }

    func test_staleSocketLateWelcomeCannotResurrectDisconnectedClientOrHijackActiveSession() async throws {
        let s1 = AuditFakeSocket()
        let s2 = AuditFakeSocket()
        let factory = AuditSocketFactory(sockets: [s1, s2])
        let client = makeEventSubClient(transport: MockHTTPClient(responses: []), factory: factory)

        let connectTask = Task { try await client.connect() }
        await s1.waitForResume()
        await client.disconnect()
        _ = await connectTask.result

        // Feed a late welcome directly into `handleMessage` from the dead socket s1
        // (simulating a buffered frame arriving after disconnect()).
        await client.handleMessageForTesting(Self.welcomeFrame(id: "late-w1", sessionID: "dead-session"), from: s1)
        XCTAssertEqual(client.currentConnectionState, .disconnected)

        // Start a new connect() on s2; a late welcome from s1 must NOT resolve s2's handshake.
        let connect2 = Task { try await client.connect() }
        await s2.waitForResume()
        try await waitUntil("s2 welcome wait parked") {
            await client.hasWelcomeWaiterForTesting
        }
        await client.handleMessageForTesting(Self.welcomeFrame(id: "late-w2", sessionID: "dead-session"), from: s1)
        let stillWaiting = await client.hasWelcomeWaiterForTesting
        XCTAssertTrue(stillWaiting, "stale socket s1 must not satisfy s2's welcome wait")

        s2.push(Self.welcomeFrame(id: "real-w2", sessionID: "live-session-2"))
        try await connect2.value
        XCTAssertEqual(client.currentConnectionState, .connected)
        await client.disconnect()
    }

    func test_409ConflictWithoutIDResolvesLiveIDOnUnsubscribe() async throws {
        let transport = MockHTTPClient(responses: [
            // 1. Initial subscribe on s1
            .json(statusCode: 202, body: Self.subRecordJSON(id: "old-sub-1", sessionID: "s1")),
            // 2. Reconnect resubscribe on s2 returns 409 WITHOUT an id field
            .json(statusCode: 409, body: #"{"error":"Conflict","status":409,"message":"subscription already exists"}"#),
            // 3. On unsubscribe, EventSubClient resolves the live ID via GET eventsub/subscriptions
            .json(statusCode: 200, body: Self.subRecordJSON(id: "resolved-sub-2", sessionID: "s2")),
            // 4. DELETE for the resolved live ID
            .json(statusCode: 204, body: ""),
            // 5. Also allow delete if old-sub-1 is attempted (not expected for unsubscribe(sub))
        ])
        let s1 = AuditFakeSocket()
        let s2 = AuditFakeSocket()
        let factory = AuditSocketFactory(sockets: [s1, s2])
        let client = makeEventSubClient(transport: transport, factory: factory)

        let c1 = Task { try await client.connect() }
        await s1.waitForResume()
        s1.push(Self.welcomeFrame(id: "w1", sessionID: "s1"))
        try await c1.value

        let sub = EventSubSubscription(type: "channel.follow", version: "2", condition: ["broadcaster_user_id": "b"])
        _ = try await client.subscribe(sub)

        // Disconnect keeping desired subscriptions, then reconnect on s2 where resubscribe gets 409 without id.
        await client.disconnect()
        let c2 = Task { try await client.connect() }
        await s2.waitForResume()
        s2.push(Self.welcomeFrame(id: "w2", sessionID: "s2"))
        try await c2.value

        // Unsubscribing must resolve the live ID on s2 and send DELETE.
        try await client.unsubscribe(sub)

        let requests = await transport.recordedRequests()
        XCTAssertEqual(requests.map(\.httpMethod), ["POST", "POST", "GET", "DELETE"])
        XCTAssertEqual(requests.last?.url?.absoluteString, "https://api.twitch.tv/helix/eventsub/subscriptions?id=resolved-sub-2")
        await client.disconnect()
    }

    func test_closeCode4003WithNoDesiredSubscriptionsStaysDisconnected() async throws {
        let s1 = AuditFakeSocket()
        let s2 = AuditFakeSocket()
        let factory = AuditSocketFactory(sockets: [s1, s2])
        let client = makeEventSubClient(
            transport: MockHTTPClient(responses: []),
            factory: factory,
            shouldKeepReconnecting: { true }
        )

        let connectTask = Task { try await client.connect() }
        await s1.waitForResume()
        s1.push(Self.welcomeFrame(id: "w1", sessionID: "s1"))
        try await connectTask.value

        // Simulate Twitch closing an unused socket with close code 4003.
        s1.failReceive(with: URLError(.networkConnectionLost), closeCode: URLSessionWebSocketTask.CloseCode(rawValue: 4003)!)
        try await waitUntil("client transitions to disconnected on 4003") {
            client.currentConnectionState == .disconnected
        }

        XCTAssertEqual(client.currentConnectionState, .disconnected)
        XCTAssertEqual(factory.createdCount, 1, "must not spin an infinite reconnect loop on 4003 with no subscriptions")
        let hasLadder = await client.hasReconnectTaskForTesting
        XCTAssertFalse(hasLadder)
    }

    func test_failedUnsubscribeAfterForgettingDisconnectDoesNotResurrectSubscription() async throws {
        let deleteGate = ResponseGate()
        let transport = MockHTTPClient(responses: [
            .json(statusCode: 202, body: Self.subRecordJSON(id: "sub-1", sessionID: "s1")),
            .gatedJSON(gate: deleteGate, statusCode: 500, body: ""),
        ])
        let s1 = AuditFakeSocket()
        let factory = AuditSocketFactory(sockets: [s1])
        let client = makeEventSubClient(transport: transport, factory: factory)

        let c1 = Task { try await client.connect() }
        await s1.waitForResume()
        s1.push(Self.welcomeFrame(id: "w1", sessionID: "s1"))
        try await c1.value

        let sub = EventSubSubscription(type: "channel.follow", version: "2", condition: ["broadcaster_user_id": "b"])
        _ = try await client.subscribe(sub)

        let unsubTask = Task { try await client.unsubscribe(sub) }
        try await waitUntil("DELETE request starts") {
            (await transport.recordedRequests()).count >= 2
        }

        // Account switch while DELETE is in flight.
        await client.disconnect(forgettingSubscriptions: true)
        await deleteGate.open()
        _ = await unsubTask.result

        let stillDesired = await client.isDesired(sub)
        XCTAssertFalse(stillDesired, "failed delete from a previous generation must not resurrect the subscription")
    }

    func test_chatRoomStaleCreateAfterForgettingDisconnectDoesNotReconnect() async throws {
        let deleteGate = ResponseGate()
        // Initial joinChat creates 6 chat subscriptions; leave deletes all 6 (held at gate).
        var responses: [MockHTTPClient.Response] = (1...6).map {
            .json(statusCode: 202, body: Self.subRecordJSON(id: "sub-\($0)", sessionID: "s1"))
        }
        responses += (1...6).map { _ in .gatedJSON(gate: deleteGate, statusCode: 204, body: "") }

        let transport = MockHTTPClient(responses: responses)
        let s1 = AuditFakeSocket()
        let s2 = AuditFakeSocket()
        let factory = AuditSocketFactory(sockets: [s1, s2])
        let client = makeEventSubClient(transport: transport, factory: factory)

        let c1 = Task { try await client.connect() }
        await s1.waitForResume()
        s1.push(Self.welcomeFrame(id: "w1", sessionID: "s1"))
        try await c1.value

        let room1 = try await client.joinChat(broadcasterID: "b1", userID: "u1")
        let leaveTask = Task { try await room1.leave() }
        try await waitUntil("all 6 room1 deletes reach transport") {
            (await transport.recordedRequests()).count >= 12
        }

        // Room 2 tries to join while Room 1's deletes are in flight; wait
        // deterministically until all 6 creates are registered before disconnecting.
        let join2Task = Task { try await client.joinChat(broadcasterID: "b1", userID: "u1") }
        try await waitUntil("join2 registers all 6 in-flight creates") {
            await client.chatRoomInFlightCreatesCountForTesting == 6
        }
        await client.disconnect(forgettingSubscriptions: true)
        await deleteGate.open()

        _ = await leaveTask.result
        do {
            _ = try await join2Task.value
            XCTFail("Expected join2 to fail after disconnect(forgettingSubscriptions: true)")
        } catch {
            // Expected.
        }
        XCTAssertEqual(factory.createdCount, 1, "stale create must never reconnect a signed-out client")
        XCTAssertEqual(client.currentConnectionState, .disconnected)
    }

    // MARK: - Helix API & Models

    func test_sendExtensionChatMessageSendsBroadcasterIDAsQueryParameter() async throws {
        let transport = MockHTTPClient(responses: [.json(statusCode: 204, body: "")])
        let api = makeHelixClient(transport: transport)

        try await api.sendExtensionChatMessage(
            broadcasterID: "12345",
            text: "Hello from extension",
            extensionID: "ext-1",
            extensionVersion: "0.0.1"
        )

        let requests = await transport.recordedRequests()
        let request = try XCTUnwrap(requests.first)
        XCTAssertEqual(request.httpMethod, "POST")
        XCTAssertEqual(request.url?.absoluteString, "https://api.twitch.tv/helix/extensions/chat?broadcaster_id=12345")
        let body = try JSONSerialization.jsonObject(with: XCTUnwrap(request.httpBody)) as? [String: Any]
        XCTAssertNil(body?["broadcaster_id"], "broadcaster_id belongs in query string, not body")
        XCTAssertEqual(body?["text"] as? String, "Hello from extension")
        XCTAssertEqual(body?["extension_id"] as? String, "ext-1")
        XCTAssertEqual(body?["extension_version"] as? String, "0.0.1")
    }

    func test_streamMarkerDecodesUppercaseURLKey() throws {
        let json = """
        {
          "id": "m1",
          "created_at": "2024-01-01T00:00:00Z",
          "description": "Highlight",
          "position_seconds": 120,
          "URL": "https://twitch.tv/twitchdev/manager/highlighter/448977076?t=0h2m0s"
        }
        """
        let marker = try JSONDecoder.twitch().decode(StreamMarker.self, from: Data(json.utf8))
        XCTAssertEqual(marker.url, "https://twitch.tv/twitchdev/manager/highlighter/448977076?t=0h2m0s")
    }

    func test_scheduleDecodesNullSegmentsAndOpenEndedEndTimeAndPopulatesMetadata() async throws {
        let json = """
        {
          "data": {
            "segments": [
              {
                "id": "seg-1",
                "start_time": "2024-01-01T00:00:00Z",
                "end_time": null,
                "title": "Open-ended stream",
                "canceled_until": null,
                "category": null,
                "is_recurring": false
              }
            ],
            "broadcaster_id": "141981764",
            "broadcaster_name": "TwitchDev",
            "broadcaster_login": "twitchdev",
            "vacation": null
          },
          "pagination": {}
        }
        """
        let nullSegmentsJSON = """
        {
          "data": {
            "segments": null,
            "broadcaster_id": "141981764",
            "broadcaster_name": "TwitchDev",
            "broadcaster_login": "twitchdev",
            "vacation": null
          },
          "pagination": {}
        }
        """
        let transport = MockHTTPClient(responses: [
            .json(statusCode: 200, body: json, headers: ["Ratelimit-Limit": "800", "Ratelimit-Remaining": "799"]),
            .json(statusCode: 200, body: nullSegmentsJSON),
        ])
        let api = makeHelixClient(transport: transport)

        let page1 = try await api.fetchChannelStreamSchedulePage(broadcasterID: "141981764")
        XCTAssertEqual(page1.schedule.segments.count, 1)
        XCTAssertNil(page1.schedule.segments.first?.endTime)
        XCTAssertEqual(page1.metadata?.statusCode, 200)
        XCTAssertEqual(page1.metadata?.rateLimit.remaining, 799)

        let page2 = try await api.fetchChannelStreamSchedulePage(broadcasterID: "141981764")
        XCTAssertTrue(page2.schedule.segments.isEmpty)

        // Duration encodes as an integer.
        let segmentBody = try JSONEncoder.twitch().encode(
            ChannelStreamScheduleSegmentCreate(
                startTime: Date(timeIntervalSince1970: 1_704_067_200),
                timezone: "America/New_York",
                isRecurring: false,
                duration: 60
            )
        )
        let dict = try JSONSerialization.jsonObject(with: segmentBody) as? [String: Any]
        XCTAssertEqual(dict?["duration"] as? Int, 60)
    }

    func test_helixClientRefreshesOn401OccurringAfter429Retry() async throws {
        let transport = MockHTTPClient(responses: [
            // 1. First Helix request gets 429 with Retry-After: 0
            .json(statusCode: 429, body: "", headers: ["Retry-After": "0"]),
            // 2. Retry after 429 gets 401 (token expired during sleep)
            .json(statusCode: 401, body: #"{"error":"Unauthorized","status":401,"message":"Invalid OAuth token"}"#),
            // 3. OAuth refresh succeeds
            .json(statusCode: 200, body: #"{"access_token":"fresh-token","refresh_token":"r2","expires_in":3600}"#),
            // 4. Retried Helix request succeeds with fresh-token
            .json(statusCode: 200, body: #"{"data":[{"id":"1","login":"u","display_name":"U","profile_image_url":"https://e.com/p.png","broadcaster_type":""}]}"#),
        ])
        let auth = TwitchAuth(
            oauthClient: TwitchOAuthClient(clientID: "cid", httpClient: transport),
            tokenStore: InMemoryTokenStore(token: OAuthToken(accessToken: "old-token", refreshToken: "r1"))
        )
        let api = HelixClient(auth: auth, clientID: "cid", httpClient: transport)

        let user = try await api.fetchUser()
        XCTAssertEqual(user.id, "1")
        let requests = await transport.recordedRequests()
        XCTAssertEqual(requests.count, 4)
        XCTAssertEqual(requests.last?.value(forHTTPHeaderField: "Authorization"), "Bearer fresh-token")
    }

    func test_rateLimitSecondsUntilResetDoesNotCrashOnOverflowAndParsesHTTPDateRetryAfter() {
        let huge = HelixRateLimit(resetAt: Date(timeIntervalSince1970: TimeInterval(Int.max)))
        XCTAssertEqual(huge.secondsUntilReset(relativeTo: Date(timeIntervalSince1970: 0)), Int.max)

        let response = HTTPURLResponse(
            url: URL(string: "https://api.twitch.tv/helix/users")!,
            statusCode: 429,
            httpVersion: "HTTP/1.1",
            headerFields: [
                "Date": "Sun, 11 Oct 2026 08:00:00 GMT",
                "Retry-After": "Sun, 11 Oct 2026 08:00:05 GMT",
            ]
        )!
        let delay = HelixClient.rateLimitRetryDelay(for: response, policy: .default)
        XCTAssertEqual(delay, .seconds(5))
    }

    func test_pagedSequenceTerminatesOnMultiStepCursorCycle() async throws {
        actor Counter {
            var count = 0
            func next() -> Int { count += 1; return count }
        }
        let counter = Counter()
        let sequence = HelixPagedSequence<Int> { cursor in
            let call = await counter.next()
            switch cursor {
            case nil: return HelixPage(data: [call], pagination: Pagination(cursor: "A"))
            case "A": return HelixPage(data: [call], pagination: Pagination(cursor: "B"))
            case "B": return HelixPage(data: [call], pagination: Pagination(cursor: "A"))
            default: return HelixPage(data: [], pagination: nil)
            }
        }
        var items: [Int] = []
        for try await item in sequence {
            items.append(item)
        }
        XCTAssertEqual(items, [1, 2, 3])
    }

    func test_emoteEndpointsPropagateRootLevelTemplateAndRoundTripSnakeCase() async throws {
        let emotePayload = """
        {
          "data": [
            {
              "id": "25",
              "name": "Kappa",
              "images": {
                "url_1x": "https://cdn.example/1x.png",
                "url_2x": "https://cdn.example/2x.png",
                "url_4x": "https://cdn.example/4x.png"
              },
              "format": ["static"],
              "scale": ["1.0", "2.0", "3.0"],
              "theme_mode": ["light", "dark"]
            }
          ],
          "template": "https://custom-cdn.example/v2/{{id}}/{{format}}/{{theme_mode}}/{{scale}}"
        }
        """
        let transport = MockHTTPClient(responses: [
            .json(statusCode: 200, body: emotePayload),
            .json(statusCode: 200, body: emotePayload),
            .json(statusCode: 200, body: emotePayload),
            .json(statusCode: 200, body: emotePayload),
        ])
        let api = makeHelixClient(transport: transport)

        let global = try await api.fetchGlobalEmotes()
        let channel = try await api.fetchChannelEmotes(broadcasterID: "b")
        let sets = try await api.fetchEmoteSets(ids: ["0"])
        let userPage = try await api.fetchUserEmotesPage(userID: "u")

        for emote in [global.first, channel.first, sets.first, userPage.data.first] {
            XCTAssertEqual(emote?.template, "https://custom-cdn.example/v2/{{id}}/{{format}}/{{theme_mode}}/{{scale}}")
            XCTAssertEqual(
                emote?.imageURL(format: "animated", theme: "dark", scale: "2.0")?.absoluteString,
                "https://custom-cdn.example/v2/25/static/dark/2.0"
            )
        }

        // Verify TwitchKeyCase round-trips url1X / imageURL1X cleanly.
        let encodedImages = try JSONEncoder.twitch().encode(
            EmoteImages(url1x: "1", url2x: "2", url4x: "4")
        )
        let imageDict = try JSONSerialization.jsonObject(with: encodedImages) as? [String: String]
        XCTAssertEqual(imageDict, ["url_1x": "1", "url_2x": "2", "url_4x": "4"])

        let encodedBadge = try JSONEncoder.twitch().encode(
            TwitchBadge(id: "1", imageURL1x: "1", imageURL2x: "2", imageURL4x: "4", title: "Sub")
        )
        let badgeDict = try JSONSerialization.jsonObject(with: encodedBadge) as? [String: Any]
        XCTAssertEqual(badgeDict?["image_url_1x"] as? String, "1")
        XCTAssertEqual(badgeDict?["image_url_2x"] as? String, "2")
        XCTAssertEqual(badgeDict?["image_url_4x"] as? String, "4")
    }

    func test_extensionSecretAndGuestStarSettingsRedactSecrets() {
        let extSecret = ExtensionSecret(content: "super-secret-jwt-key", activeAt: .now, expiresAt: .now)
        let guestStar = GuestStarSettings(
            isModeratorSendLiveEnabled: true,
            slotCount: 4,
            isBrowserSourceAudioEnabled: true,
            browserSourceToken: "obs-browser-secret-token"
        )
        for (value, secret) in [(extSecret as Any, "super-secret-jwt-key"), (guestStar as Any, "obs-browser-secret-token")] {
            var dumped = ""
            dump(value, to: &dumped)
            for output in [String(describing: value), String(reflecting: value), dumped] {
                XCTAssertFalse(output.contains(secret), "\(secret) leaked in: \(output)")
            }
        }
    }

    func test_rawDataEndpointsWrapDecodingErrorsInHelixError() async throws {
        let transport = MockHTTPClient(responses: [
            .json(statusCode: 200, body: "not-json"),
            .json(statusCode: 200, body: "not-json"),
            .json(statusCode: 200, body: "not-json"),
        ])
        let api = makeHelixClient(transport: transport)

        do {
            _ = try await api.fetchUserActiveExtensions()
            XCTFail("Expected decodingFailed")
        } catch HelixError.decodingFailed {}

        do {
            _ = try await api.updateUserExtensions(UserActiveExtensionsData())
            XCTFail("Expected decodingFailed")
        } catch HelixError.decodingFailed {}

        do {
            _ = try await api.fetchExtensionLiveChannelsPage(extensionID: "ext")
            XCTFail("Expected decodingFailed")
        } catch HelixError.decodingFailed {}

        let rawTransport = RawBytesHTTPClient(statusCode: 200, data: Data([0xFF, 0xFE]))
        let rawAuth = TwitchAuth(
            oauthClient: TwitchOAuthClient(clientID: "cid", httpClient: rawTransport),
            tokenStore: InMemoryTokenStore(token: OAuthToken(accessToken: "token"))
        )
        let rawAPI = HelixClient(auth: rawAuth, clientID: "cid", httpClient: rawTransport)
        do {
            _ = try await rawAPI.fetchChannelICalendar(broadcasterID: "b")
            XCTFail("Expected decodingFailed")
        } catch HelixError.decodingFailed {}
    }

    func test_validationBoundsConduitTransportPubSubAndResolveUnbanRequest() async throws {
        let transport = MockHTTPClient(responses: [
            .json(statusCode: 200, body: #"{"data":[]}"#),
            .json(statusCode: 200, body: #"{"data":[{"id":"u1","broadcaster_id":"b","broadcaster_login":"bl","broadcaster_name":"BN","user_id":"2","user_login":"ul","user_name":"UN","text":"sorry","status":"approved","created_at":"2024-01-01T00:00:00Z","resolution_text":"Welcome back"}]}"#),
            .json(statusCode: 204, body: ""),
        ])
        let api = makeHelixClient(transport: transport)

        // Polls cap at 20, predictions at 25, drops allows 1000.
        do {
            _ = try await api.fetchPollsPage(broadcasterID: "b", first: 21)
            XCTFail("Expected badRequest")
        } catch HelixError.badRequest {}

        do {
            _ = try await api.fetchPredictionsPage(broadcasterID: "b", first: 26)
            XCTFail("Expected badRequest")
        } catch HelixError.badRequest {}

        do {
            _ = try await api.fetchPredictionsPage(broadcasterID: "b", ids: Array(repeating: "p", count: 26))
            XCTFail("Expected badRequest")
        } catch HelixError.badRequest {}

        _ = try await api.fetchDropsEntitlementsPage(first: 1_000)

        // Conduit shard transport rejects .conduit and .unknown.
        XCTAssertThrowsError(try EventSubConduitShardTransport(method: .conduit).validate())
        XCTAssertThrowsError(try EventSubConduitShardTransport(method: .unknown("other")).validate())

        // resolveUnbanRequest forwards optional resolution_text.
        _ = try await api.resolveUnbanRequest(
            broadcasterID: "b",
            moderatorID: "m",
            unbanRequestID: "u1",
            status: .approved,
            resolutionText: "Welcome back"
        )

        // Global PubSub broadcast works without broadcasterID.
        try await api.sendExtensionPubSubMessage(
            ExtensionPubSubMessage(target: ["global"], isGlobalBroadcast: true, message: "{}")
        )

        let requests = await transport.recordedRequests()
        XCTAssertEqual(requests[0].url?.absoluteString, "https://api.twitch.tv/helix/entitlements/drops?first=1000")
        XCTAssertTrue(requests[1].url?.absoluteString.contains("resolution_text=Welcome%20back") == true)
        let pubSubBody = try JSONSerialization.jsonObject(with: XCTUnwrap(requests[2].httpBody)) as? [String: Any]
        XCTAssertNil(pubSubBody?["broadcaster_id"])
        XCTAssertEqual(pubSubBody?["is_global_broadcast"] as? Bool, true)
    }

    func test_eventSubModelsDecodeAnonymousChatNotificationBatchedDropsV1UnlockedEmoteAndResolveFields() throws {
        // 1. Anonymous channel.chat.notification
        let anonJSON = """
        {
          "broadcaster_user_id": "1",
          "broadcaster_user_login": "b",
          "broadcaster_user_name": "B",
          "chatter_user_id": null,
          "chatter_user_login": null,
          "chatter_user_name": null,
          "chatter_is_anonymous": true,
          "color": "",
          "badges": [],
          "system_message": "An anonymous user gifted a Tier 1 sub!",
          "message_id": "m1",
          "message": {"text": "", "fragments": []},
          "notice_type": "sub_gift"
        }
        """
        let anonEvent = EventSubEvent.decode(type: "channel.chat.notification", payload: Data(anonJSON.utf8))
        guard case .chatNotification(let chatNote) = anonEvent else {
            return XCTFail("Expected .chatNotification, got \(anonEvent)")
        }
        XCTAssertEqual(chatNote.chatterIsAnonymous, true)
        XCTAssertNil(chatNote.chatterUserID)
        XCTAssertNil(chatNote.chatterUserLogin)
        XCTAssertNil(chatNote.chatterUserName)

        // 2. Unbatched single-object drop.entitlement.grant
        let singleDropJSON = """
        {
          "id": "grant-1",
          "data": {
            "organization_id": "org-1",
            "category_id": "cat-1",
            "entitlement_id": "ent-1",
            "benefit_id": "ben-1"
          }
        }
        """
        let singleDrop = EventSubEvent.decode(type: "drop.entitlement.grant", payload: Data(singleDropJSON.utf8))
        guard case .dropEntitlementGrant(let grant) = singleDrop else {
            return XCTFail("Expected .dropEntitlementGrant, got \(singleDrop)")
        }
        XCTAssertEqual(grant.id, "grant-1")
        XCTAssertEqual(grant.data?.count, 1)
        XCTAssertEqual(grant.data?.first?.entitlementID, "ent-1")

        // 3. Batched webhook drop.entitlement.grant using plural "events"
        let batchedDropEnvelope = """
        {
          "subscription": {
            "id": "sub-1",
            "status": "enabled",
            "type": "drop.entitlement.grant",
            "version": "1",
            "condition": {"organization_id": "org-1"},
            "transport": {"method": "webhook", "callback": "https://example.com/cb"},
            "created_at": "2024-01-01T00:00:00Z",
            "cost": 0
          },
          "events": [
            {"id": "g1", "data": {"entitlement_id": "e1"}},
            {"id": "g2", "data": {"entitlement_id": "e2"}}
          ]
        }
        """
        let batchedEvent = EventSubEvent.decodeNotification(
            type: "drop.entitlement.grant",
            envelope: Data(batchedDropEnvelope.utf8),
            shape: .webhook
        )
        guard case .dropEntitlementGrant(let batchGrant) = batchedEvent else {
            return XCTFail("Expected .dropEntitlementGrant, got \(batchedEvent)")
        }
        XCTAssertEqual(batchGrant.data?.compactMap(\.entitlementID), ["e1", "e2"])
        XCTAssertEqual(batchGrant.grants?.compactMap(\.id), ["g1", "g2"])
        XCTAssertEqual(batchGrant.grants?.compactMap { $0.data?.entitlementID }, ["e1", "e2"])

        // 4. v1 automatic reward with unlocked_emote {id, name}
        let v1RewardJSON = """
        {
          "broadcaster_user_id": "1",
          "broadcaster_user_login": "b",
          "broadcaster_user_name": "B",
          "user_id": "2",
          "user_login": "u",
          "user_name": "U",
          "id": "r1",
          "reward": {
            "type": "random_sub_emote_unlock",
            "cost": 100,
            "unlocked_emote": {"id": "301", "name": "Pog"}
          },
          "redeemed_at": "2024-01-01T00:00:00Z"
        }
        """
        let rewardEvent = EventSubEvent.decode(
            type: "channel.channel_points_automatic_reward_redemption.add",
            payload: Data(v1RewardJSON.utf8)
        )
        guard case .channelPointsAutomaticRewardRedemptionAdd(let redemption) = rewardEvent else {
            return XCTFail("Expected automatic reward redemption, got \(rewardEvent)")
        }
        XCTAssertEqual(redemption.reward.unlockedEmote?.id, "301")
        XCTAssertEqual(redemption.reward.unlockedEmote?.name, "Pog")

        // 5. EventSubUnbanRequest resolve fields & EventSubPoll endsAt
        let unbanResolveJSON = """
        {
          "id": "ub-1",
          "broadcaster_user_id": "1",
          "broadcaster_user_login": "b",
          "broadcaster_user_name": "B",
          "moderator_user_id": "9",
          "moderator_user_login": "mod",
          "moderator_user_name": "Mod",
          "user_id": "2",
          "user_login": "u",
          "user_name": "U",
          "resolution_text": "All good",
          "status": "approved"
        }
        """
        let unbanEvent = try JSONDecoder.twitch().decode(EventSubUnbanRequest.self, from: Data(unbanResolveJSON.utf8))
        XCTAssertEqual(unbanEvent.status, .approved)
        XCTAssertEqual(unbanEvent.resolutionText, "All good")
        XCTAssertEqual(unbanEvent.moderatorUserLogin, "mod")

        let pollBeginJSON = """
        {
          "id": "p1",
          "broadcaster_user_id": "1",
          "broadcaster_user_login": "b",
          "broadcaster_user_name": "B",
          "title": "Next game?",
          "choices": [{"id": "c1", "title": "Yes"}],
          "started_at": "2024-01-01T00:00:00Z",
          "ends_at": "2024-01-01T00:05:00Z"
        }
        """
        let poll = try JSONDecoder.twitch().decode(EventSubPoll.self, from: Data(pollBeginJSON.utf8))
        XCTAssertEqual(poll.endsAt, TwitchDateParser.date(from: "2024-01-01T00:05:00Z"))

        // 6. TwitchChannel null tags, empty URL tolerance, SubscriptionTier case-insensitivity & Hashable enums
        let channelNullTags = """
        {
          "broadcaster_id": "1",
          "broadcaster_name": "B",
          "title": "Hi",
          "game_name": "Chatting",
          "game_id": "509658",
          "tags": null,
          "broadcaster_language": "en"
        }
        """
        let channel = try JSONDecoder.twitch().decode(TwitchChannel.self, from: Data(channelNullTags.utf8))
        XCTAssertEqual(channel.tags, [])

        let raidEmptyURL = """
        {"user_id":"1","user_login":"u","user_name":"U","viewer_count":5,"profile_image_url":""}
        """
        let raid = try JSONDecoder.twitch().decode(EventSubChatNotification.Raid.self, from: Data(raidEmptyURL.utf8))
        XCTAssertNil(raid.profileImageURL)

        XCTAssertEqual(SubscriptionTier(rawValue: "prime"), .prime)
        XCTAssertEqual(TwitchStreamType(rawValue: "rerun"), .rerun)
        let tierSet: Set<SubscriptionTier> = [.tier1, .prime]
        XCTAssertEqual(tierSet.count, 2)
    }

    // MARK: - Helpers

    private func waitUntil(
        _ description: String,
        timeoutIterations: Int = 1_000,
        condition: @Sendable () async -> Bool
    ) async throws {
        for _ in 0..<timeoutIterations {
            if await condition() {
                return
            }
            try await Task.sleep(for: .milliseconds(1))
        }
        XCTFail("Timed out waiting for: \(description)")
    }

    private func makeHelixClient(transport: MockHTTPClient) -> HelixClient {
        let auth = TwitchAuth(
            oauthClient: TwitchOAuthClient(clientID: "cid", httpClient: transport),
            tokenStore: InMemoryTokenStore(token: OAuthToken(accessToken: "token"))
        )
        return HelixClient(auth: auth, clientID: "cid", httpClient: transport)
    }

    private func makeEventSubClient(
        transport: MockHTTPClient,
        factory: AuditSocketFactory,
        shouldKeepReconnecting: @escaping @Sendable () async -> Bool = { false }
    ) -> EventSubClient {
        EventSubClient(
            api: makeHelixClient(transport: transport),
            shouldKeepReconnecting: shouldKeepReconnecting,
            pathMonitor: MockNetworkPathMonitor(),
            socketFactory: { factory.make($0) }
        )
    }

    private static func welcomeFrame(id: String, sessionID: String) -> String {
        """
        {
          "metadata": {
            "message_id": "\(id)",
            "message_type": "session_welcome",
            "message_timestamp": "2024-01-01T00:00:00Z"
          },
          "payload": {
            "session": {
              "id": "\(sessionID)",
              "status": "connected",
              "keepalive_timeout_seconds": 30,
              "reconnect_url": null,
              "connected_at": "2024-01-01T00:00:00Z"
            }
          }
        }
        """
    }

    private static func subRecordJSON(id: String, sessionID: String) -> String {
        """
        {
          "data": [
            {
              "id": "\(id)",
              "status": "enabled",
              "type": "channel.follow",
              "version": "2",
              "condition": {"broadcaster_user_id": "b"},
              "transport": {"method": "websocket", "session_id": "\(sessionID)"},
              "created_at": "2024-01-01T00:00:00Z",
              "cost": 0
            }
          ]
        }
        """
    }
}

private struct RawBytesHTTPClient: HTTPClient {
    let statusCode: Int
    let data: Data

    func data(for request: URLRequest) async throws -> (Data, URLResponse) {
        let response = HTTPURLResponse(
            url: request.url ?? URL(string: "https://api.twitch.tv/helix")!,
            statusCode: statusCode,
            httpVersion: "HTTP/1.1",
            headerFields: [:]
        )!
        return (data, response)
    }
}

private actor FailingSaveTokenStore: TwitchTokenStore {
    private var token: OAuthToken?
    init(initial: OAuthToken?) { self.token = initial }
    func loadToken() async throws -> OAuthToken? { token }
    func saveToken(_ token: OAuthToken) async throws { throw KeychainError.saveFailed(errSecInteractionNotAllowed) }
    func deleteToken() async throws { token = nil }
}

private actor FailingDeleteTokenStore: TwitchTokenStore {
    private var token: OAuthToken?
    init(initial: OAuthToken?) { self.token = initial }
    func loadToken() async throws -> OAuthToken? { token }
    func saveToken(_ token: OAuthToken) async throws { self.token = token }
    func deleteToken() async throws { throw KeychainError.deleteFailed(errSecInteractionNotAllowed) }
}

private actor GatedSaveTokenStore: TwitchTokenStore {
    private var token: OAuthToken?
    private let saveGate: ResponseGate
    private let gateOnlyFirstSave: Bool
    private var saveAttempts = 0
    private(set) var pendingSaveCount = 0
    private(set) var deleteCount = 0

    init(initial: OAuthToken?, saveGate: ResponseGate, gateOnlyFirstSave: Bool = false) {
        self.token = initial
        self.saveGate = saveGate
        self.gateOnlyFirstSave = gateOnlyFirstSave
    }

    func loadToken() async throws -> OAuthToken? { token }

    func saveToken(_ token: OAuthToken) async throws {
        saveAttempts += 1
        let shouldGate = !gateOnlyFirstSave || saveAttempts == 1
        if shouldGate {
            pendingSaveCount += 1
            await saveGate.wait()
            pendingSaveCount -= 1
        }
        self.token = token
    }

    func deleteToken() async throws {
        deleteCount += 1
        token = nil
    }
}

private final class AuditFakeSocket: EventSubWebSocket, @unchecked Sendable {
    private let lock = NSLock()
    private var resumed = false
    private var resumeWaiters: [CheckedContinuation<Void, Never>] = []
    private var queued: [Result<URLSessionWebSocketTask.Message, any Error>] = []
    private var receiveWaiter: CheckedContinuation<URLSessionWebSocketTask.Message, any Error>?
    private var _closeCode: URLSessionWebSocketTask.CloseCode = .invalid

    var closeCode: URLSessionWebSocketTask.CloseCode {
        lock.lock()
        defer { lock.unlock() }
        return _closeCode
    }

    func resume() {
        lock.lock()
        resumed = true
        let waiters = resumeWaiters
        resumeWaiters.removeAll()
        lock.unlock()
        waiters.forEach { $0.resume() }
    }

    func waitForResume() async {
        await withCheckedContinuation { continuation in
            lock.lock()
            if resumed {
                lock.unlock()
                continuation.resume()
            } else {
                resumeWaiters.append(continuation)
                lock.unlock()
            }
        }
    }

    func push(_ text: String) {
        enqueue(.success(.string(text)))
    }

    func failReceive(with error: any Error, closeCode: URLSessionWebSocketTask.CloseCode = .abnormalClosure) {
        lock.lock()
        _closeCode = closeCode
        lock.unlock()
        enqueue(.failure(error))
    }

    func cancel(with closeCode: URLSessionWebSocketTask.CloseCode, reason: Data?) {
        enqueue(.failure(URLError(.cancelled)))
    }

    func receive() async throws -> URLSessionWebSocketTask.Message {
        try await withCheckedThrowingContinuation { continuation in
            lock.lock()
            if !queued.isEmpty {
                let next = queued.removeFirst()
                lock.unlock()
                continuation.resume(with: next)
            } else {
                receiveWaiter = continuation
                lock.unlock()
            }
        }
    }

    private func enqueue(_ item: Result<URLSessionWebSocketTask.Message, any Error>) {
        lock.lock()
        if let waiter = receiveWaiter {
            receiveWaiter = nil
            lock.unlock()
            waiter.resume(with: item)
        } else {
            queued.append(item)
            lock.unlock()
        }
    }
}

private final class AuditSocketFactory: @unchecked Sendable {
    private let lock = NSLock()
    private var sockets: [AuditFakeSocket]
    private var index = 0

    init(sockets: [AuditFakeSocket]) {
        self.sockets = sockets
    }

    var createdCount: Int {
        lock.lock()
        defer { lock.unlock() }
        return index
    }

    func make(_ url: URL) -> any EventSubWebSocket {
        lock.lock()
        defer { lock.unlock() }
        let socket = index < sockets.count ? sockets[index] : AuditFakeSocket()
        index += 1
        return socket
    }
}
