import Foundation

/// Channel information for a broadcaster.
///
/// Returned by `GET /helix/channels?broadcaster_id=`.
/// Updated via `PATCH /helix/channels?broadcaster_id=` (requires `channel:manage:broadcast`).
///
/// - SeeAlso: [Get Channel Information](https://dev.twitch.tv/docs/api/reference/#get-channel-information)
/// - SeeAlso: [Modify Channel Information](https://dev.twitch.tv/docs/api/reference/#modify-channel-information)
public struct TwitchChannel: Codable, Sendable, Equatable {
    /// Broadcaster's user ID.
    public let broadcasterID: String

    /// Broadcaster's login name.
    public let broadcasterLogin: String?

    /// Broadcaster's display name.
    public let broadcasterName: String

    /// Current stream title (editable via `updateChannelInfo`).
    public let title: String

    /// Name of the game/category being streamed.
    public let gameName: String

    /// ID of the game/category (used when updating channel info).
    public let gameID: String

    /// Channel tags (e.g., ["English", "FPS", "Competitive"]).
    public let tags: [String]

    /// Primary broadcast language (ISO 639-1 code, e.g., "en").
    public let broadcasterLanguage: String

    /// Stream delay in seconds (partners only, requires user access token).
    public let delay: Int?

    /// Content classification labels applied to the channel.
    public let contentClassificationLabels: [String]?

    /// Whether the channel is marked as branded content.
    public let isBrandedContent: Bool?

    /// Creates a value directly, for example in tests or SwiftUI previews.
    public init(
        broadcasterID: String,
        broadcasterLogin: String? = nil,
        broadcasterName: String,
        title: String,
        gameName: String,
        gameID: String,
        tags: [String],
        broadcasterLanguage: String,
        delay: Int? = nil,
        contentClassificationLabels: [String]? = nil,
        isBrandedContent: Bool? = nil
    ) {
        self.broadcasterID = broadcasterID
        self.broadcasterLogin = broadcasterLogin
        self.broadcasterName = broadcasterName
        self.title = title
        self.gameName = gameName
        self.gameID = gameID
        self.tags = tags
        self.broadcasterLanguage = broadcasterLanguage
        self.delay = delay
        self.contentClassificationLabels = contentClassificationLabels
        self.isBrandedContent = isBrandedContent
    }

    private enum CodingKeys: String, CodingKey {
        case broadcasterID
        case broadcasterLogin
        case broadcasterName
        case title
        case gameName
        case gameID
        case tags
        case broadcasterLanguage
        case delay
        case contentClassificationLabels
        case isBrandedContent
    }

    /// Tolerates `"tags": null` (which Twitch sends on channels with no tags).
    public init(from decoder: any Decoder) throws {
        let container = try decoder.container(keyedBy: CodingKeys.self)
        broadcasterID = try container.decode(String.self, forKey: .broadcasterID)
        broadcasterLogin = try container.decodeIfPresent(String.self, forKey: .broadcasterLogin)
        broadcasterName = try container.decode(String.self, forKey: .broadcasterName)
        title = try container.decode(String.self, forKey: .title)
        gameName = try container.decode(String.self, forKey: .gameName)
        gameID = try container.decode(String.self, forKey: .gameID)
        tags = try container.decodeIfPresent([String].self, forKey: .tags) ?? []
        broadcasterLanguage = try container.decode(String.self, forKey: .broadcasterLanguage)
        delay = try container.decodeIfPresent(Int.self, forKey: .delay)
        contentClassificationLabels = try container.decodeIfPresent([String].self, forKey: .contentClassificationLabels)
        isBrandedContent = try container.decodeIfPresent(Bool.self, forKey: .isBrandedContent)
    }
}
