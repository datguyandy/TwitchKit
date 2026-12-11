import Foundation
import os

private let scheduleLogger = Logger(subsystem: "com.twitchkit", category: "schedule")

func parseDeprecatedScheduleDuration(_ raw: String?) -> Int? {
    guard let raw, !raw.isEmpty else { return nil }
    guard let minutes = Int(raw) else {
        scheduleLogger.warning("Ignoring non-numeric schedule segment duration string; pass an Int (minutes, 30...1380)")
        return nil
    }
    return minutes
}

extension HelixClient {
    /// Gets one page of a broadcaster's stream schedule.
    ///
    /// - Parameters:
    ///   - broadcasterID: The broadcaster's user ID.
    ///   - segmentIDs: Optional schedule segment IDs.
    ///   - startTime: Optional lower bound for returned segments.
    ///   - utcOffset: Optional offset such as `"-05:00"`.
    ///   - first: Optional page size. Twitch currently allows up to 25 for schedules.
    ///   - cursor: Optional cursor returned by a previous page.
    /// - Returns: A schedule page.
    /// - SeeAlso: [Get Channel Stream Schedule](https://dev.twitch.tv/docs/api/reference/#get-channel-stream-schedule)
    public func fetchChannelStreamSchedulePage(
        broadcasterID: String,
        segmentIDs: [String] = [],
        startTime: Date? = nil,
        utcOffset: String? = nil,
        first: Int? = nil,
        after cursor: String? = nil
    ) async throws -> ChannelStreamSchedulePage {
        var queryItems = [URLQueryItem(name: "broadcaster_id", value: broadcasterID)]
        queryItems += HelixQuery.items("id", values: segmentIDs)
        HelixQuery.append(startTime.map { URLQueryItem(name: "start_time", value: TwitchDateParser.string(from: $0)) }, to: &queryItems)
        HelixQuery.append(HelixQuery.item("utc_offset", utcOffset), to: &queryItems)
        try HelixQuery.appendPagination(to: &queryItems, first: first, after: cursor, validRange: 1...25)

        let (data, metadata) = try await requestRawDataWithMetadata(
            endpoint: "schedule",
            queryItems: queryItems
        )
        let envelope = try decodeScheduleEnvelope(from: data)
        return ChannelStreamSchedulePage(
            schedule: envelope.data,
            pagination: envelope.pagination,
            metadata: metadata
        )
    }

    /// Gets a broadcaster's schedule as an iCalendar string.
    ///
    /// - Parameter broadcasterID: The broadcaster's user ID.
    /// - Returns: Raw iCalendar text.
    /// - SeeAlso: [Get Channel iCalendar](https://dev.twitch.tv/docs/api/reference/#get-channel-icalendar)
    public func fetchChannelICalendar(broadcasterID: String) async throws -> String {
        let data = try await requestRawData(
            endpoint: "schedule/icalendar",
            queryItems: [URLQueryItem(name: "broadcaster_id", value: broadcasterID)]
        )
        guard let text = String(data: data, encoding: .utf8) else {
            throw HelixError.decodingFailed("Invalid UTF-8 iCalendar response")
        }
        return text
    }

    /// Updates a broadcaster's stream schedule settings.
    ///
    /// Twitch accepts these settings as query parameters, not a request body,
    /// so the provided fields are serialized into the request URL.
    ///
    /// - Parameters:
    ///   - broadcasterID: The broadcaster's user ID.
    ///   - settings: Schedule settings to update.
    /// - SeeAlso: [Update Channel Stream Schedule](https://dev.twitch.tv/docs/api/reference/#update-channel-stream-schedule)
    public func updateChannelStreamSchedule(
        broadcasterID: String,
        with settings: ChannelStreamScheduleSettingsUpdate
    ) async throws {
        var queryItems = [URLQueryItem(name: "broadcaster_id", value: broadcasterID)]
        HelixQuery.append(
            settings.isVacationEnabled.map { URLQueryItem(name: "is_vacation_enabled", value: String($0)) },
            to: &queryItems
        )
        HelixQuery.append(
            settings.vacationStartTime.map { URLQueryItem(name: "vacation_start_time", value: TwitchDateParser.string(from: $0)) },
            to: &queryItems
        )
        HelixQuery.append(
            settings.vacationEndTime.map { URLQueryItem(name: "vacation_end_time", value: TwitchDateParser.string(from: $0)) },
            to: &queryItems
        )
        HelixQuery.append(HelixQuery.item("timezone", settings.timezone), to: &queryItems)

        try await requestNoContent(
            endpoint: "schedule/settings",
            method: "PATCH",
            queryItems: queryItems
        )
    }

    /// Creates a stream schedule segment.
    ///
    /// - Parameters:
    ///   - broadcasterID: The broadcaster's user ID.
    ///   - segment: The segment to create.
    /// - Returns: The created schedule.
    /// - SeeAlso: [Create Channel Stream Schedule Segment](https://dev.twitch.tv/docs/api/reference/#create-channel-stream-schedule-segment)
    public func createChannelStreamScheduleSegment(
        broadcasterID: String,
        segment: ChannelStreamScheduleSegmentCreate
    ) async throws -> ChannelStreamSchedule {
        let data = try await requestRawData(
            endpoint: "schedule/segment",
            method: "POST",
            queryItems: [URLQueryItem(name: "broadcaster_id", value: broadcasterID)],
            body: try JSONEncoder.twitch().encode(segment)
        )
        return try decodeScheduleEnvelope(from: data).data
    }

    /// Updates a stream schedule segment.
    ///
    /// - Parameters:
    ///   - broadcasterID: The broadcaster's user ID.
    ///   - segmentID: The schedule segment ID.
    ///   - update: Segment fields to update.
    /// - Returns: The updated schedule.
    /// - SeeAlso: [Update Channel Stream Schedule Segment](https://dev.twitch.tv/docs/api/reference/#update-channel-stream-schedule-segment)
    public func updateChannelStreamScheduleSegment(
        broadcasterID: String,
        segmentID: String,
        with update: ChannelStreamScheduleSegmentUpdate
    ) async throws -> ChannelStreamSchedule {
        let data = try await requestRawData(
            endpoint: "schedule/segment",
            method: "PATCH",
            queryItems: [
                URLQueryItem(name: "broadcaster_id", value: broadcasterID),
                URLQueryItem(name: "id", value: segmentID)
            ],
            body: try JSONEncoder.twitch().encode(update)
        )
        return try decodeScheduleEnvelope(from: data).data
    }

    /// Deletes a stream schedule segment.
    ///
    /// - Parameters:
    ///   - broadcasterID: The broadcaster's user ID.
    ///   - segmentID: The schedule segment ID.
    /// - SeeAlso: [Delete Channel Stream Schedule Segment](https://dev.twitch.tv/docs/api/reference/#delete-channel-stream-schedule-segment)
    public func deleteChannelStreamScheduleSegment(
        broadcasterID: String,
        segmentID: String
    ) async throws {
        try await requestNoContent(
            endpoint: "schedule/segment",
            method: "DELETE",
            queryItems: [
                URLQueryItem(name: "broadcaster_id", value: broadcasterID),
                URLQueryItem(name: "id", value: segmentID)
            ]
        )
    }

    private func decodeScheduleEnvelope(from data: Data) throws -> ScheduleEnvelope {
        do {
            return try JSONDecoder.twitch().decode(ScheduleEnvelope.self, from: data)
        } catch {
            throw HelixError.decodingFailed(error.localizedDescription)
        }
    }
}

/// Schedule endpoints return `data` as a single object — not the usual
/// Helix `data` array — so `HelixResponse` cannot decode them.
private struct ScheduleEnvelope: Decodable {
    let data: ChannelStreamSchedule
    let pagination: Pagination?
}

public struct ChannelStreamSchedulePage: Sendable, Equatable {
    public let schedule: ChannelStreamSchedule
    public let pagination: Pagination?
    public let metadata: HelixResponseMetadata?

    /// Creates a schedule page directly, for example in tests or SwiftUI previews.
    public init(
        schedule: ChannelStreamSchedule,
        pagination: Pagination? = nil,
        metadata: HelixResponseMetadata? = nil
    ) {
        self.schedule = schedule
        self.pagination = pagination
        self.metadata = metadata
    }

    public var nextCursor: String? {
        pagination?.cursor
    }
}

public struct ChannelStreamSchedule: Decodable, Sendable, Equatable {
    public let segments: [ChannelStreamScheduleSegment]
    public let broadcasterID: String
    public let broadcasterName: String
    public let broadcasterLogin: String
    public let vacation: ChannelStreamScheduleVacation?

    /// Creates a value directly, for example in tests or SwiftUI previews.
    public init(
        segments: [ChannelStreamScheduleSegment],
        broadcasterID: String,
        broadcasterName: String,
        broadcasterLogin: String,
        vacation: ChannelStreamScheduleVacation? = nil
    ) {
        self.segments = segments
        self.broadcasterID = broadcasterID
        self.broadcasterName = broadcasterName
        self.broadcasterLogin = broadcasterLogin
        self.vacation = vacation
    }

    private enum CodingKeys: String, CodingKey {
        case segments
        case broadcasterID
        case broadcasterName
        case broadcasterLogin
        case vacation
    }

    /// Twitch sends `"segments": null` when a broadcaster has no upcoming segments.
    public init(from decoder: any Decoder) throws {
        let container = try decoder.container(keyedBy: CodingKeys.self)
        segments = try container.decodeIfPresent([ChannelStreamScheduleSegment].self, forKey: .segments) ?? []
        broadcasterID = try container.decode(String.self, forKey: .broadcasterID)
        broadcasterName = try container.decode(String.self, forKey: .broadcasterName)
        broadcasterLogin = try container.decode(String.self, forKey: .broadcasterLogin)
        vacation = try container.decodeIfPresent(ChannelStreamScheduleVacation.self, forKey: .vacation)
    }
}

public struct ChannelStreamScheduleSegment: Decodable, Sendable, Equatable {
    public let id: String
    public let startTime: Date
    /// End time of the scheduled broadcast, or `nil` when the segment has no specified duration.
    public let endTime: Date?
    public let title: String
    public let canceledUntil: Date?
    public let category: Category?
    public let isRecurring: Bool

    /// Creates a value directly, for example in tests or SwiftUI previews.
    public init(
        id: String,
        startTime: Date,
        endTime: Date? = nil,
        title: String,
        canceledUntil: Date? = nil,
        category: Category? = nil,
        isRecurring: Bool
    ) {
        self.id = id
        self.startTime = startTime
        self.endTime = endTime
        self.title = title
        self.canceledUntil = canceledUntil
        self.category = category
        self.isRecurring = isRecurring
    }

    private enum CodingKeys: String, CodingKey {
        case id
        case startTime
        case endTime
        case title
        case canceledUntil
        case category
        case isRecurring
    }

    public init(from decoder: any Decoder) throws {
        let container = try decoder.container(keyedBy: CodingKeys.self)
        id = try container.decode(String.self, forKey: .id)
        startTime = try container.decode(Date.self, forKey: .startTime)
        endTime = try container.decodeFlexibleDateIfPresent(forKey: .endTime)
        title = try container.decode(String.self, forKey: .title)
        canceledUntil = try container.decodeFlexibleDateIfPresent(forKey: .canceledUntil)
        category = try container.decodeIfPresent(Category.self, forKey: .category)
        isRecurring = try container.decode(Bool.self, forKey: .isRecurring)
    }

    public struct Category: Decodable, Sendable, Equatable {
        public let id: String
        public let name: String

        /// Creates a value directly, for example in tests or SwiftUI previews.
        public init(
            id: String,
            name: String
        ) {
            self.id = id
            self.name = name
        }
    }
}

public struct ChannelStreamScheduleVacation: Codable, Sendable, Equatable {
    public let startTime: Date
    public let endTime: Date

    /// Creates a value directly, for example in tests or SwiftUI previews.
    public init(
        startTime: Date,
        endTime: Date
    ) {
        self.startTime = startTime
        self.endTime = endTime
    }
}

public struct ChannelStreamScheduleSettingsUpdate: Encodable, Sendable, Equatable {
    public let isVacationEnabled: Bool?
    public let vacationStartTime: Date?
    public let vacationEndTime: Date?
    public let timezone: String?

    public init(
        isVacationEnabled: Bool? = nil,
        vacationStartTime: Date? = nil,
        vacationEndTime: Date? = nil,
        timezone: String? = nil
    ) {
        self.isVacationEnabled = isVacationEnabled
        self.vacationStartTime = vacationStartTime
        self.vacationEndTime = vacationEndTime
        self.timezone = timezone
    }
}

public struct ChannelStreamScheduleSegmentCreate: Encodable, Sendable, Equatable {
    public let startTime: Date
    public let timezone: String
    public let isRecurring: Bool
    /// Scheduled length in minutes (`30...1380`).
    public let duration: Int?
    public let categoryID: String?
    public let title: String?

    public init(
        startTime: Date,
        timezone: String,
        isRecurring: Bool,
        duration: Int? = nil,
        categoryID: String? = nil,
        title: String? = nil
    ) {
        self.startTime = startTime
        self.timezone = timezone
        self.isRecurring = isRecurring
        self.duration = duration
        self.categoryID = categoryID
        self.title = title
    }

    @available(*, deprecated, message: "Pass duration as an Int (minutes, 30...1380).")
    public init(
        startTime: Date,
        timezone: String,
        isRecurring: Bool,
        duration: String?,
        categoryID: String? = nil,
        title: String? = nil
    ) {
        self.init(
            startTime: startTime,
            timezone: timezone,
            isRecurring: isRecurring,
            duration: parseDeprecatedScheduleDuration(duration),
            categoryID: categoryID,
            title: title
        )
    }
}

public struct ChannelStreamScheduleSegmentUpdate: Encodable, Sendable, Equatable {
    public let startTime: Date?
    /// Scheduled length in minutes (`30...1380`).
    public let duration: Int?
    public let categoryID: String?
    public let title: String?
    public let isCanceled: Bool?
    public let timezone: String?

    public init(
        startTime: Date? = nil,
        duration: Int? = nil,
        categoryID: String? = nil,
        title: String? = nil,
        isCanceled: Bool? = nil,
        timezone: String? = nil
    ) {
        self.startTime = startTime
        self.duration = duration
        self.categoryID = categoryID
        self.title = title
        self.isCanceled = isCanceled
        self.timezone = timezone
    }

    @available(*, deprecated, message: "Pass duration as an Int (minutes, 30...1380).")
    public init(
        startTime: Date? = nil,
        duration: String?,
        categoryID: String? = nil,
        title: String? = nil,
        isCanceled: Bool? = nil,
        timezone: String? = nil
    ) {
        self.init(
            startTime: startTime,
            duration: parseDeprecatedScheduleDuration(duration),
            categoryID: categoryID,
            title: title,
            isCanceled: isCanceled,
            timezone: timezone
        )
    }
}
