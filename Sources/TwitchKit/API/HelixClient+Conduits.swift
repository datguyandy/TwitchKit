import Foundation

extension HelixClient {
    /// Gets EventSub conduits for the authenticated client.
    public func fetchConduits() async throws -> [EventSubConduit] {
        let response: HelixResponse<EventSubConduit> = try await request(endpoint: "eventsub/conduits")
        return response.data
    }

    /// Creates an EventSub conduit.
    public func createConduit(shardCount: Int) async throws -> EventSubConduit {
        let response: HelixResponse<EventSubConduit> = try await request(
            endpoint: "eventsub/conduits",
            method: "POST",
            body: try JSONEncoder.twitch().encode(ConduitCreateRequest(shardCount: shardCount))
        )
        guard let conduit = response.data.first else { throw HelixError.emptyResponse }
        return conduit
    }

    /// Updates an EventSub conduit's shard count.
    public func updateConduit(id: String, shardCount: Int) async throws -> EventSubConduit {
        let response: HelixResponse<EventSubConduit> = try await request(
            endpoint: "eventsub/conduits",
            method: "PATCH",
            body: try JSONEncoder.twitch().encode(ConduitUpdateRequest(id: id, shardCount: shardCount))
        )
        guard let conduit = response.data.first else { throw HelixError.emptyResponse }
        return conduit
    }

    /// Deletes an EventSub conduit.
    public func deleteConduit(id: String) async throws {
        try await requestNoContent(
            endpoint: "eventsub/conduits",
            method: "DELETE",
            queryItems: [URLQueryItem(name: "id", value: id)]
        )
    }

    /// Gets one page of EventSub conduit shards.
    ///
    /// Twitch's Get Conduit Shards endpoint does not support a `first` page-size parameter.
    public func fetchConduitShardsPage(
        conduitID: String,
        status: ConduitShardStatus? = nil,
        after cursor: String? = nil
    ) async throws -> HelixPage<EventSubConduitShard> {
        var queryItems = [URLQueryItem(name: "conduit_id", value: conduitID)]
        HelixQuery.append(HelixQuery.item("status", status?.rawValue), to: &queryItems)
        HelixQuery.append(HelixQuery.item("after", cursor), to: &queryItems)

        let response: HelixResponse<EventSubConduitShard> = try await request(
            endpoint: "eventsub/conduits/shards",
            queryItems: queryItems
        )
        return response.page
    }

    @available(*, deprecated, message: "Get Conduit Shards does not support a `first` parameter; call fetchConduitShardsPage(conduitID:status:after:) instead.")
    public func fetchConduitShardsPage(
        conduitID: String,
        status: ConduitShardStatus? = nil,
        first: Int?,
        after cursor: String? = nil
    ) async throws -> HelixPage<EventSubConduitShard> {
        _ = first
        return try await fetchConduitShardsPage(conduitID: conduitID, status: status, after: cursor)
    }

    /// Returns an async sequence of EventSub conduit shards.
    ///
    /// Get Conduit Shards does not support a `first` page-size parameter.
    ///
    /// - Parameters:
    ///   - conduitID: The conduit whose shards are returned.
    ///   - status: Optional shard status filter.
    /// - Returns: A lazy async sequence that requests the next page as needed.
    /// - SeeAlso: [Get Conduit Shards](https://dev.twitch.tv/docs/api/reference/#get-conduit-shards)
    public func conduitShards(
        conduitID: String,
        status: ConduitShardStatus? = nil
    ) -> HelixPagedSequence<EventSubConduitShard> {
        HelixPagedSequence { cursor in
            try await fetchConduitShardsPage(conduitID: conduitID, status: status, after: cursor)
        }
    }

    @available(*, deprecated, message: "Get Conduit Shards does not support a page size; call conduitShards(conduitID:status:) instead.")
    public func conduitShards(
        conduitID: String,
        status: ConduitShardStatus? = nil,
        pageSize: Int?
    ) -> HelixPagedSequence<EventSubConduitShard> {
        _ = pageSize
        return conduitShards(conduitID: conduitID, status: status)
    }

    /// Updates one or more EventSub conduit shards.
    ///
    /// Twitch responds with HTTP 202 and reports per-shard outcomes: shards it accepted in
    /// `data` and shards it rejected in `errors`. The request can succeed while individual
    /// shards fail, so check ``ConduitShardUpdateResult/errors`` for partial failures.
    ///
    /// - Parameters:
    ///   - conduitID: The conduit whose shards are updated.
    ///   - shards: The shard transport updates to apply.
    /// - Returns: The per-shard successes and failures reported by Twitch.
    /// - SeeAlso: [Update Conduit Shards](https://dev.twitch.tv/docs/api/reference/#update-conduit-shards)
    public func updateConduitShards(
        conduitID: String,
        shards: [EventSubConduitShardUpdate]
    ) async throws -> ConduitShardUpdateResult {
        guard (1...100).contains(shards.count) else {
            throw HelixError.badRequest(.fallback(status: 400, message: "Between 1 and 100 conduit shards are required"))
        }
        for shard in shards {
            try shard.transport.validate()
        }
        let data = try await requestRawData(
            endpoint: "eventsub/conduits/shards",
            method: "PATCH",
            body: try JSONEncoder.twitch().encode(ConduitShardsUpdateRequest(
                conduitID: conduitID,
                shards: shards
            )),
            acceptedStatusCodes: [200, 202],
            fallbackMessage: "Conduit shard update response expected"
        )
        do {
            let envelope = try JSONDecoder.twitch().decode(ConduitShardsUpdateResponse.self, from: data)
            return ConduitShardUpdateResult(updated: envelope.data, errors: envelope.errors ?? [])
        } catch {
            throw HelixError.decodingFailed(error.localizedDescription)
        }
    }
}

private struct ConduitCreateRequest: Encodable {
    let shardCount: Int
}

private struct ConduitUpdateRequest: Encodable {
    let id: String
    let shardCount: Int
}

private struct ConduitShardsUpdateRequest: Encodable {
    let conduitID: String
    let shards: [EventSubConduitShardUpdate]
}

private struct ConduitShardsUpdateResponse: Decodable {
    let data: [EventSubConduitShard]
    let errors: [ConduitShardUpdateError]?
}

public struct EventSubConduit: Decodable, Sendable, Equatable {
    public let id: String
    public let shardCount: Int

    /// Creates a value directly, for example in tests or SwiftUI previews.
    public init(
        id: String,
        shardCount: Int
    ) {
        self.id = id
        self.shardCount = shardCount
    }
}

public struct EventSubConduitShard: Decodable, Sendable, Equatable {
    public let id: String
    public let status: ConduitShardStatus
    public let transport: EventSubConduitShardTransport

    /// Creates a value directly, for example in tests or SwiftUI previews.
    public init(
        id: String,
        status: ConduitShardStatus,
        transport: EventSubConduitShardTransport
    ) {
        self.id = id
        self.status = status
        self.transport = transport
    }
}

public struct EventSubConduitShardUpdate: Encodable, Sendable, Equatable {
    public let id: String
    public let transport: EventSubConduitShardTransport

    public init(id: String, transport: EventSubConduitShardTransport) {
        self.id = id
        self.transport = transport
    }
}

/// The outcome of an Update Conduit Shards request, including per-shard failures.
public struct ConduitShardUpdateResult: Sendable, Equatable {
    /// Shards Twitch updated successfully.
    public let updated: [EventSubConduitShard]

    /// Shards Twitch failed to update.
    public let errors: [ConduitShardUpdateError]

    /// Creates an update result.
    ///
    /// - Parameters:
    ///   - updated: Shards Twitch updated successfully.
    ///   - errors: Shards Twitch failed to update.
    public init(updated: [EventSubConduitShard], errors: [ConduitShardUpdateError]) {
        self.updated = updated
        self.errors = errors
    }
}

/// A per-shard failure reported by Update Conduit Shards.
public struct ConduitShardUpdateError: Decodable, Sendable, Equatable {
    /// The ID of the shard that failed to update.
    public let id: String

    /// The reason the shard update failed.
    public let message: String

    /// An error code describing the failure, when Twitch includes one.
    public let code: String?

    /// Creates a per-shard failure.
    ///
    /// - Parameters:
    ///   - id: The ID of the shard that failed to update.
    ///   - message: The reason the shard update failed.
    ///   - code: An error code describing the failure, if any.
    public init(id: String, message: String, code: String? = nil) {
        self.id = id
        self.message = message
        self.code = code
    }
}

public struct EventSubConduitShardTransport: Codable, Sendable, Equatable {
    public let method: EventSubTransportMethod
    public let callback: URL?
    public let secret: String?
    public let sessionID: String?

    public init(
        method: EventSubTransportMethod,
        callback: URL? = nil,
        secret: String? = nil,
        sessionID: String? = nil
    ) {
        self.method = method
        self.callback = callback
        self.secret = secret
        self.sessionID = sessionID
    }

    /// Applies the same callback and secret rules as subscription transports, so a
    /// bad webhook shard fails locally instead of as a per-shard Twitch error.
    func validate() throws {
        switch method {
        case .webhook:
            guard let callback else {
                throw HelixError.badRequest(.fallback(status: 400, message: "Webhook callback URL is required"))
            }
            try EventSubSubscriptionTransport.webhook(callback: callback, secret: secret ?? "").validate()
        case .websocket:
            try EventSubSubscriptionTransport.websocket(sessionID: sessionID ?? "").validate()
        case .conduit, .unknown:
            throw HelixError.badRequest(
                .fallback(status: 400, message: "Conduit shard transport method must be webhook or websocket, got '\(method.rawValue)'")
            )
        }
    }
}

/// The webhook secret never appears in `description`, `debugDescription` or `dump(_:)` output.
extension EventSubConduitShardTransport: CustomStringConvertible, CustomDebugStringConvertible, CustomReflectable {
    public var description: String {
        var fields = ["method: \(method.rawValue)"]
        if let callback { fields.append("callback: \(callback.absoluteString)") }
        if secret != nil { fields.append("secret: \(redactedPlaceholder)") }
        if let sessionID { fields.append("sessionID: \(sessionID)") }
        return "EventSubConduitShardTransport(\(fields.joined(separator: ", ")))"
    }

    public var debugDescription: String { description }

    public var customMirror: Mirror {
        Mirror(
            self,
            children: [
                "method": method,
                "callback": callback as Any,
                "secret": secret == nil ? "nil" : redactedPlaceholder,
                "sessionID": sessionID as Any,
            ],
            displayStyle: .struct
        )
    }
}
