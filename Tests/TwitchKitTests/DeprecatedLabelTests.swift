import Foundation
import XCTest
@testable import TwitchKit

/// The pre-rename argument labels must keep compiling and forward to the new
/// declarations. Marked deprecated so calling the old spellings doesn't warn.
final class DeprecatedLabelTests: XCTestCase {
    @available(*, deprecated)
    func testOldClientLabelsStillBuildClients() {
        let client = TwitchClient(clientId: "client-id", tokenStore: InMemoryTokenStore())
        XCTAssertEqual(client.clientID, "client-id")
        XCTAssertEqual(client.clientId, "client-id")

        let auth = TwitchAuth(clientId: "client-id", redirectUri: "myapp://oauth")
        let url = auth.implicitGrantURL(scopes: [.userReadChat])
        XCTAssertTrue(url.absoluteString.contains("redirect_uri=myapp://oauth"), url.absoluteString)
        XCTAssertEqual(TwitchAuth.redirectUri, TwitchAuth.redirectURI)

        let oauth = TwitchOAuthClient(clientId: "client-id", redirectUri: "myapp://oauth2")
        let oauthURL = oauth.implicitGrantURL(scopes: [.userReadChat])
        XCTAssertTrue(oauthURL.absoluteString.contains("redirect_uri=myapp://oauth2"), oauthURL.absoluteString)

        let store = KeychainTokenStore(clientId: "client-id", namespace: "ns")
        _ = store
    }

    @available(*, deprecated)
    func testOldRequestInitializerLabelsForward() {
        XCTAssertEqual(ChannelInfoUpdate(gameId: "509658").gameID, "509658")
        XCTAssertEqual(PollCreateRequest(broadcasterId: "b", title: "Q", choices: [], duration: 60).broadcasterID, "b")
        XCTAssertEqual(PredictionCreateRequest(broadcasterId: "b", title: "P", outcomes: [], predictionWindow: 60).broadcasterID, "b")
        XCTAssertEqual(AutoModMessage(msgId: "m", msgText: "t").msgID, "m")
        let optionalDuration: String? = "60"
        let nilDuration: String? = nil
        XCTAssertEqual(
            ChannelStreamScheduleSegmentCreate(
                startTime: .now,
                timezone: "UTC",
                isRecurring: false,
                duration: optionalDuration,
                categoryId: "cat"
            ).duration,
            60
        )
        XCTAssertNil(
            ChannelStreamScheduleSegmentCreate(
                startTime: .now,
                timezone: "UTC",
                isRecurring: false,
                duration: nilDuration
            ).duration
        )
        XCTAssertEqual(
            ChannelStreamScheduleSegmentUpdate(duration: optionalDuration, categoryId: "cat").categoryID,
            "cat"
        )
        XCTAssertNil(
            ChannelStreamScheduleSegmentUpdate(duration: nilDuration).duration
        )
    }

    func testDefaultedInitializersAreNotAmbiguous() {
        // Only the new initializers match when the renamed parameter is omitted.
        XCTAssertNil(ChannelInfoUpdate(title: "Title").gameID)
        XCTAssertNil(ChannelStreamScheduleSegmentUpdate(title: "Stream").categoryID)
    }

    @available(*, deprecated)
    func testOldIsLiveLabelStillBuildsClients() {
        let api = HelixClient(
            tokenProvider: TwitchTokenProvider(
                oauthClient: TwitchOAuthClient(clientId: "client"),
                tokenStore: InMemoryTokenStore(token: OAuthToken(accessToken: "token"))
            ),
            clientId: "client",
            httpClient: MockHTTPClient(responses: [])
        )
        let eventSub = EventSubClient(api: api, isLive: { true }, pathMonitor: MockNetworkPathMonitor())
        XCTAssertEqual(eventSub.currentConnectionState, .disconnected)

        let client = TwitchClient(
            clientID: "client-id",
            tokenStore: InMemoryTokenStore(),
            isLive: { true },
            pathMonitor: MockNetworkPathMonitor()
        )
        XCTAssertEqual(client.clientID, "client-id")

        let oldClient = TwitchClient(
            clientId: "client-id",
            tokenStore: InMemoryTokenStore(),
            isLive: { true },
            pathMonitor: MockNetworkPathMonitor()
        )
        XCTAssertEqual(oldClient.clientId, "client-id")
    }

    func testShouldKeepReconnectingDefaultIsNotAmbiguous() {
        // Omitting the reconnect closure matches only the new initializer.
        let client = TwitchClient(clientID: "client-id", tokenStore: InMemoryTokenStore(), pathMonitor: MockNetworkPathMonitor())
        XCTAssertEqual(client.clientID, "client-id")
    }

    @available(*, deprecated)
    func testOldMethodLabelsForward() async throws {
        let transport = MockHTTPClient(responses: [
            .json(statusCode: 200, body: #"{"data":[{"message_id":"m1","is_sent":true}]}"#),
            .json(statusCode: 200, body: #"{"data":[]}"#),
            .json(statusCode: 200, body: #"{"data":[]}"#),
            .json(statusCode: 200, body: #"{"data":[]}"#),
        ])
        let api = HelixClient(
            tokenProvider: TwitchTokenProvider(
                oauthClient: TwitchOAuthClient(clientID: "client"),
                tokenStore: InMemoryTokenStore(token: OAuthToken(accessToken: "token"))
            ),
            clientID: "client",
            httpClient: transport
        )

        let sent = try await api.sendChatMessage(broadcasterId: "b", senderId: "s", message: "hi")
        let stream = try await api.fetchStream(forUserID: "u")
        // The old spelling keeps its original contract: a missing channel throws.
        do {
            _ = try await api.fetchChannelInfo(forBroadcasterID: "deleted")
            XCTFail("Expected notFound")
        } catch HelixError.notFound {
            // Expected.
        }
        let optionalFirst: Int? = 50
        let nilFirst: Int? = nil
        _ = try await api.fetchConduitShardsPage(conduitID: "c1", first: optionalFirst)
        _ = api.conduitShards(conduitID: "c1", pageSize: nilFirst)

        XCTAssertTrue(sent.isSent)
        XCTAssertNil(stream)
        let requests = await transport.recordedRequests()
        XCTAssertEqual(requests.map { $0.value(forHTTPHeaderField: "Client-Id") }, ["client", "client", "client", "client"])
        XCTAssertEqual(requests[1].url?.absoluteString, "https://api.twitch.tv/helix/streams?user_id=u&first=1")
        XCTAssertEqual(requests[3].url?.absoluteString, "https://api.twitch.tv/helix/eventsub/conduits/shards?conduit_id=c1")
    }
}
