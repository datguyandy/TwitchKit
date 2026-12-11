import Foundation
import os

private let logger = Logger(subsystem: "com.twitchkit", category: "eventsub")

/// Minimal seam over `URLSessionWebSocketTask` — just the three members
/// ``EventSubClient`` actually uses — so tests can drive the client with a
/// scripted fake socket instead of the network.
///
/// `AnyObject` is required, not stylistic: the client compares sockets by
/// identity (`===`) to reject stale callbacks from superseded connections,
/// and keys its receive loops by `ObjectIdentifier`. Value-typed conformers
/// would silently break both.
public protocol EventSubWebSocket: AnyObject, Sendable {
    func resume()
    func cancel(with closeCode: URLSessionWebSocketTask.CloseCode, reason: Data?)
    func receive() async throws -> URLSessionWebSocketTask.Message
    /// The close code received from the server when the socket closes, or `.invalid` if none.
    var closeCode: URLSessionWebSocketTask.CloseCode { get }
}

extension EventSubWebSocket {
    public var closeCode: URLSessionWebSocketTask.CloseCode { .invalid }
}

// Same-module conformance of the real socket type to our own protocol.
// `resume()` is inherited from `URLSessionTask`; `cancel(with:reason:)` and
// the async `receive()` are `URLSessionWebSocketTask`'s own API — all three
// match the protocol requirements exactly, so the extension body is empty.
extension URLSessionWebSocketTask: EventSubWebSocket {}

public actor EventSubClient {
    /// A new stream of parsed EventSub events.
    ///
    /// Every access returns an independent stream, so any number of consumers
    /// can iterate at once and each receives every event. Cancelling one
    /// consumer (for example a SwiftUI `.task` whose view disappears) ends only
    /// that stream; accessing `events` again starts a fresh one. Events that
    /// arrive while no stream of the client exists at all are buffered (per
    /// the client's buffering policy, for up to 30 seconds) and delivered to
    /// the next ``events`` or ``notifications`` consumer.
    public nonisolated var events: AsyncStream<EventSubEvent> {
        eventBroadcaster.makeStream { $0.notification.event }
    }

    /// A new stream of events with Twitch's metadata: the message ID and
    /// timestamp, and the ID, type, version and condition of the subscription
    /// that delivered each one.
    ///
    /// Behaves like ``events`` (independent per access, buffered while
    /// nobody iterates). Webhook requests decode to the same
    /// ``EventSubNotification`` type, so one handler can serve both
    /// transports.
    public nonisolated var notifications: AsyncStream<EventSubNotification> {
        eventBroadcaster.makeStream { $0.notification }
    }

    /// A new stream of the events that belong to one broadcaster's channel.
    ///
    /// An event belongs to the channel when the subscription that delivered
    /// it names the broadcaster in its condition (`broadcaster_user_id`, or
    /// either side of a raid or shoutout). That covers every subscription
    /// type, including ones TwitchKit doesn't model yet, and includes the
    /// channel's revocations and ``EventSubEvent/subscriptionFailed(_:_:)``
    /// events. Each call returns an independent stream, like ``events``, but
    /// it receives only events sent after it was created (nothing buffered
    /// earlier), so create it before subscribing.
    ///
    /// - Parameter broadcasterID: The broadcaster's user ID.
    public nonisolated func events(for broadcasterID: String) -> AsyncStream<EventSubEvent> {
        eventBroadcaster.makeStream(replayingBacklog: false) { $0.belongs(to: broadcasterID) ? $0.notification.event : nil }
    }

    /// A new stream of one broadcaster's events with Twitch's metadata. Routes
    /// like ``events(for:)``.
    ///
    /// - Parameter broadcasterID: The broadcaster's user ID.
    public nonisolated func notifications(for broadcasterID: String) -> AsyncStream<EventSubNotification> {
        eventBroadcaster.makeStream(replayingBacklog: false) { $0.belongs(to: broadcasterID) ? $0.notification : nil }
    }

    private let eventBroadcaster: AsyncBroadcaster<RoutedEvent>

    /// An event with the condition of the subscription that delivered it,
    /// which is what `events(for:)` routes on. Client-generated events have
    /// no metadata but still have a condition.
    struct RoutedEvent: Sendable {
        let notification: EventSubNotification
        let condition: [String: String]

        private static let broadcasterConditionKeys = [
            "broadcaster_user_id", "to_broadcaster_user_id", "from_broadcaster_user_id",
        ]

        func belongs(to broadcasterID: String) -> Bool {
            Self.broadcasterConditionKeys.contains { condition[$0] == broadcasterID }
        }
    }

    /// A new stream of connection-state transitions, suitable for driving UI
    /// such as a "Reconnecting…" indicator.
    ///
    /// Every access returns an independent stream that starts with the
    /// current state (once there is one) and then receives each transition,
    /// so observers that start late still learn where the client is.
    public nonisolated var connectionState: AsyncStream<ConnectionState> {
        connectionStateBroadcaster.makeStream()
    }
    private let connectionStateBroadcaster: AsyncBroadcaster<ConnectionState>

    /// The most recent connection state, or `.disconnected` before the first
    /// ``connect(timeout:)``.
    public nonisolated var currentConnectionState: ConnectionState {
        connectionStateBroadcaster.latestValue ?? .disconnected
    }
    private var lastEmittedState: ConnectionState?

    private let api: HelixClient
    nonisolated let shouldKeepReconnecting: @Sendable () async -> Bool
    private let pathMonitor: any NetworkPathMonitoring
    private var pathMonitorTask: Task<Void, Never>?
    private var isNetworkAvailable = true   // optimistic until told otherwise

    private let socketFactory: @Sendable (URL) -> any EventSubWebSocket
    // JSONDecoder is not Sendable, but actor isolation serializes all access;
    // caching one here avoids two decoder allocations per received message
    // (the envelope pass in handleMessage and the typed notification pass).
    private let messageDecoder = JSONDecoder.twitch()
    private var webSocketTask: (any EventSubWebSocket)?
    /// Candidate socket opened during a Twitch `session_reconnect` handoff
    /// until it delivers `session_welcome` and replaces `webSocketTask`.
    private var pendingReconnectTask: (any EventSubWebSocket)?
    private var sessionID: String?
    private var pendingSubscriptionDeletes: Set<String> = []
    private var receiveTasks: [ObjectIdentifier: Task<Void, Never>] = [:]
    private var keepaliveTask: Task<Void, Never>?
    private var reconnectTask: Task<Void, Never>?
    private var nextReconnectTaskID: UInt64 = 0
    private var activeReconnectTaskID: UInt64 = 0
    private var keepaliveDeadline: ContinuousClock.Instant?
    private var keepaliveTimeout: Int = 10
    private var reconnectAttempts: Int = 0
    private var shouldReconnect = false
    private var isConnecting = false
    private var desiredSubscriptions: Set<EventSubSubscription> = []
    /// The record id `subscribe()` returned for each desired subscription.
    /// Kept across reconnects, even though re-creating a subscription gives it
    /// a new id, so callers can always unsubscribe with the id they were given.
    private var desiredSubscriptionsByID: [String: EventSubSubscription] = [:]
    /// Record ids of subscriptions created on the current session.
    private var activeSubscriptionsByID: [String: EventSubSubscription] = [:]
    /// Subscriptions known to be live on the current session (including ones
    /// that answered 409 without naming an existing id).
    private var confirmedSessionSubscriptions: Set<EventSubSubscription> = []

    // Chat-room bookkeeping, used by `joinChat` (ChatRoom.swift). Several
    // rooms can need the same subscription (a chat view and a mini-player on
    // one channel), so each subscription is claimed per room and removed only
    // when the last room using it leaves, and only if a room created it.
    /// How many joined (or joining) rooms use each subscription.
    var chatRoomClaims: [EventSubSubscription: Int] = [:]
    /// Subscriptions a room created, which the last leaving room removes.
    var chatRoomCreatedSubscriptions: Set<EventSubSubscription> = []
    /// In-flight creates, shared by concurrent joins of the same channel.
    var chatRoomInFlightCreates: [EventSubSubscription: (id: UInt64, task: Task<Void, any Error>)] = [:]
    /// In-flight deletes from rooms leaving, which a new join waits out.
    var chatRoomInFlightDeletes: [EventSubSubscription: (id: UInt64, task: Task<Void, any Error>)] = [:]
    /// Monotonic counter identifying in-flight chat room create/delete tasks.
    var nextChatRoomTaskID: UInt64 = 0

    /// Whether the client currently wants `subscription`, however it was added.
    func isDesired(_ subscription: EventSubSubscription) -> Bool {
        desiredSubscriptions.contains(subscription)
    }

    private func isActiveOnCurrentSession(_ subscription: EventSubSubscription) -> Bool {
        activeSubscriptionsByID.values.contains(subscription)
            || confirmedSessionSubscriptions.contains(subscription)
    }

    private var seenMessageIDs: Set<String> = []
    private var seenMessageIDOrder: [String] = []
    private var seenMessageIDHead: Int = 0

    private static let websocketURL = URL(string: "wss://eventsub.wss.twitch.tv/ws")!

    /// Bound on the duplicate-suppression cache (`seenMessageIDs`). The cache
    /// deliberately SURVIVES reconnects — Twitch replays notifications across
    /// them within its redelivery window — and is evicted FIFO at this size,
    /// so it never grows unbounded on a long-lived connection. Only an
    /// explicit `disconnect()` clears it.
    private static let maxSeenMessageIDs = 4_096

    /// Creates an EventSub WebSocket client.
    ///
    /// - Parameters:
    ///   - api: Helix client used to create (and re-create) subscriptions.
    ///   - shouldKeepReconnecting: Asked before each reconnect attempt. While
    ///     it returns `true` (the default), the client retries forever with a
    ///     short, 5s-capped backoff. When it returns `false`, the client gives
    ///     up after 5 failed attempts (~31s of cumulative backoff): it emits
    ///     `.disconnected` and parks, and won't retry until the network path
    ///     drops and returns (which resets the attempts) or `connect()` is
    ///     called again. Return `false` when the app no longer needs the
    ///     connection, for example when no chat view is open.
    ///   - pathMonitor: Network-path monitor driving path-aware reconnects.
    ///   - socketFactory: Creates the WebSocket for a given URL. Defaults to
    ///     `URLSessionHTTPClient.ephemeralSession.webSocketTask(with:)` (no cookies or cache); tests inject fakes here.
    ///   - eventBufferingPolicy: Buffering policy for each ``events`` stream, and
    ///     for events held while nobody is iterating.
    public init(
        api: HelixClient,
        shouldKeepReconnecting: @escaping @Sendable () async -> Bool = { true },
        pathMonitor: any NetworkPathMonitoring = NWPathNetworkMonitor(),
        socketFactory: @escaping @Sendable (URL) -> any EventSubWebSocket = { URLSessionHTTPClient.ephemeralSession.webSocketTask(with: $0) },
        eventBufferingPolicy: AsyncStream<EventSubEvent>.Continuation.BufferingPolicy = .bufferingNewest(1_000)
    ) {
        self.api = api
        self.shouldKeepReconnecting = shouldKeepReconnecting
        self.pathMonitor = pathMonitor
        self.socketFactory = socketFactory
        eventBroadcaster = AsyncBroadcaster(
            bufferingPolicy: convertBufferingPolicy(eventBufferingPolicy),
            backlogPolicy: convertBufferingPolicy(eventBufferingPolicy),
            replaysLatest: false
        )
        // Transitions are few, but an app that never observes them must not
        // accumulate them forever: keep only the newest while nobody listens.
        connectionStateBroadcaster = AsyncBroadcaster(
            bufferingPolicy: .bufferingNewest(32),
            backlogPolicy: .bufferingNewest(32),
            replaysLatest: true
        )
    }

    deinit {
        reconnectTask?.cancel()
        pathMonitorTask?.cancel()
        pathMonitor.cancel()
        for task in receiveTasks.values {
            task.cancel()
        }
        keepaliveTask?.cancel()
        pendingReconnectTask?.cancel(with: .goingAway, reason: nil)
        webSocketTask?.cancel(with: .goingAway, reason: nil)
        welcomeContinuation?.resume(throwing: HelixError.networkError("EventSub client deallocated"))
        eventBroadcaster.finish()
        connectionStateBroadcaster.finish()
    }

    // MARK: - Public

    /// Continuation used to make connect() wait for session_welcome before returning.
    private var welcomeContinuation: CheckedContinuation<Void, any Error>?

    /// Monotonic counter handing each welcome wait a unique identity token.
    private var nextWelcomeWaitID: UInt64 = 0

    /// Identity of the wait whose continuation is currently stored in
    /// `welcomeContinuation`. A cancellation handler may only tear down its
    /// OWN wait — a later attempt can supersede the stored continuation, and a
    /// stale cancellation must not kill the newer attempt's wait.
    private var welcomeWaitID: UInt64 = 0

    /// Test seam: replaces the socket-opening body of a connect() attempt
    /// so the connect-coalescing logic can be exercised without any socket
    /// at all — it bypasses even the `socketFactory` seam (see
    /// EventSubConnectionStateTests). Always nil in production.
    private var connectBodyForTesting: (@Sendable () async throws -> Void)?

    /// Internal, for tests only — see `connectBodyForTesting`.
    func setConnectBodyForTesting(_ body: @escaping @Sendable () async throws -> Void) {
        connectBodyForTesting = body
    }

    /// Internal, for tests only — true while a connect() attempt is in flight.
    var isConnectingForTesting: Bool { isConnecting }

    /// Internal, for tests only — drives the private welcome-wait machinery
    /// directly, since `connectBodyForTesting` replaces the whole socket-open
    /// body and therefore never reaches it (see EventSubLifecycleTests).
    func waitForWelcomeForTesting(timeout: Duration) async throws {
        try await waitForWelcome(timeout: timeout)
    }

    /// Internal, for tests only — resumes the parked welcome wait the way the
    /// session_welcome handler does (mechanics only; no session state is set).
    func deliverWelcomeForTesting() {
        welcomeContinuation?.resume()
        welcomeContinuation = nil
    }

    /// Internal, for tests only — whether a reconnect ladder task exists.
    var hasReconnectTaskForTesting: Bool { reconnectTask != nil }

    /// Internal, for tests only — the last network path status handled.
    var isNetworkAvailableForTesting: Bool { isNetworkAvailable }

    /// Internal, for tests only — failed reconnect attempts in this outage.
    var reconnectAttemptsForTesting: Int { reconnectAttempts }

    /// Internal, for tests only — record ids active on the current session.
    var activeSubscriptionIDsForTesting: Set<String> { Set(activeSubscriptionsByID.keys) }

    /// Internal, for tests only — true while a welcome wait is parked.
    var hasWelcomeWaiterForTesting: Bool { welcomeContinuation != nil }

    /// Internal, for tests only — number of in-flight chat room subscription creates.
    var chatRoomInFlightCreatesCountForTesting: Int { chatRoomInFlightCreates.count }

    /// Internal, for tests only — feeds a raw message directly into `handleMessage`
    /// as if delivered by `socket`, exercising socket-identity guards directly.
    func handleMessageForTesting(_ text: String, from socket: any EventSubWebSocket) {
        handleMessage(.string(text), from: socket)
    }

    /// Internal, for tests only — arms the keepalive watchdog the way a
    /// session_welcome/session_keepalive message does.
    func armKeepaliveForTesting() {
        updateKeepaliveDeadline()
    }

    /// The in-flight connect() attempt, if any. One shared client serves
    /// every consumer on an account (e.g. one chat session per open
    /// channel), so a second connect() landing while the first is
    /// mid-handshake is normal operation — those callers await this task
    /// and share its outcome instead of erroring.
    private var inFlightConnect: Task<Void, any Error>?

    /// Bumped by `disconnect(forgettingSubscriptions: true)`, so a
    /// `subscribe()` that was in flight doesn't record its subscription for
    /// the next session (the next account's, after a switch).
    private(set) var subscriptionGeneration: UInt64 = 0

    /// Connects to EventSub and waits for the session to be established.
    ///
    /// Returns at once when already connected, and joins a `connect()` that
    /// is already in progress. If the client is reconnecting after a dropped
    /// socket, this stops that attempt and connects now; if connecting fails,
    /// the client goes back to reconnecting.
    ///
    /// Subscriptions the client still wants, for example after
    /// ``disconnect(forgettingSubscriptions:)`` or after the reconnect ladder
    /// gave up, are re-created on the new session before this returns. A subscription Twitch rejects
    /// outright is reported as ``EventSubEvent/subscriptionFailed(_:_:)``; a
    /// transient failure doesn't fail the call, and the client keeps retrying
    /// the missing subscriptions in the background.
    public func connect(timeout: Duration = .seconds(15)) async throws {
        if sessionID != nil {
            return
        }
        // Coalesce concurrent callers onto the in-flight attempt: they
        // succeed together or fail with the same underlying error.
        if let inFlightConnect {
            try await inFlightConnect.value
            return
        }

        // A reconnect ladder mid-attempt would race this one: each attempt
        // supersedes the other's welcome wait, and whichever fails cleans up
        // by cancelling every receive loop, including the survivor's. Stop
        // the ladder and let this attempt take over.
        let interruptedLadder = lastEmittedState == .reconnecting ? reconnectTask : nil
        if let interruptedLadder {
            interruptedLadder.cancel()
            reconnectTask = nil
        }

        startConnectionLifecycle()
        isConnecting = true
        // Unstructured Task (inheriting this actor's isolation) so the
        // attempt's lifetime is owned by the client, not the first
        // caller — a cancelled initiator must not tear the handshake out
        // from under the coalesced waiters.
        let attempt = Task {
            if let interruptedLadder {
                await interruptedLadder.value
                // disconnect() may have cancelled this connect() while the
                // ladder wound down, and a newer connect() may already have set
                // shouldReconnect = true; never open a socket for a cancelled attempt.
                guard !Task.isCancelled, shouldReconnect else {
                    throw HelixError.networkError("EventSub disconnected")
                }
                if sessionID != nil {
                    // The ladder connected before it stopped; finish its work.
                    emit(.connected)
                    await resubscribeAfterConnect()
                    return
                }
            }
            do {
                if let connectBodyForTesting {
                    try await connectBodyForTesting()
                } else {
                    try await openConnection(to: Self.websocketURL, resetReconnectAttempts: true, timeout: timeout)
                    // Without this, a manual connect() left the new session with
                    // no subscriptions: Twitch closes an unused socket after ~10s,
                    // and only the reconnect that followed re-created them.
                    await resubscribeAfterConnect()
                }
            } catch {
                // Hand reconnecting back to the ladder this attempt replaced.
                if interruptedLadder != nil, shouldReconnect, sessionID == nil {
                    emit(.reconnecting)
                    reconnectTask?.cancel()
                    reconnectTask = makeReconnectTask()
                }
                throw error
            }
        }
        inFlightConnect = attempt
        defer {
            if inFlightConnect == attempt {
                inFlightConnect = nil
                isConnecting = false
            }
        }
        try await attempt.value
    }

    /// Marks the client as intending to be connected and begins path monitoring,
    /// emitting `.connecting`. `connect()` calls this before opening the socket;
    /// it is the seam that ties network monitoring to an intended-connected lifecycle.
    func startConnectionLifecycle() {
        shouldReconnect = true
        emit(.connecting)
        startPathMonitorIfNeeded()
    }

    // MARK: - Connection State

    /// Emits a connection state, deduping so rapid flaps don't spam identical states.
    private func emit(_ state: ConnectionState) {
        guard state != lastEmittedState else { return }
        lastEmittedState = state
        connectionStateBroadcaster.yield(state)
    }

    // MARK: - Network Path Monitoring

    private func startPathMonitorIfNeeded() {
        guard pathMonitorTask == nil else { return }
        pathMonitor.start()
        // Read the stream now, right after start(): each start after a
        // cancel makes a new one, so a task reading it later (after a quick
        // disconnect and connect) would iterate the NEXT session's stream,
        // and, being cancelled, finish it.
        let updates = pathMonitor.pathUpdates
        // Capture the stream, not the client, to iterate it: a single
        // `guard let self` before the loop would pin the client alive while
        // suspended on the stream, making deinit unreachable. Instead, self
        // is re-acquired per update, so a strong reference exists only while
        // one update is handled.
        pathMonitorTask = Task { [weak self] in
            for await status in updates {
                guard !Task.isCancelled else { return }
                guard let self else { return }
                await self.handlePathStatus(status)
            }
        }
    }

    private func handlePathStatus(_ status: NetworkPathStatus) {
        // Ignore queued updates delivered after an explicit disconnect().
        guard !Task.isCancelled, shouldReconnect else { return }
        switch status {
        case .unsatisfied:
            isNetworkAvailable = false
            // Stop hammering a dead network: cancel the in-flight backoff sleep.
            reconnectTask?.cancel()
            reconnectTask = nil
            if sessionID == nil { emit(.waitingForNetwork) }
        case .satisfied:
            let wasOffline = !isNetworkAvailable
            isNetworkAvailable = true
            guard wasOffline else { return }
            if sessionID == nil {
                reconnectAttempts = 0           // reset backoff — restore is "attempt 1"
                // A connect() in flight is already connecting; a ladder would
                // supersede its welcome wait. Let it finish (its failure is
                // the caller's to handle).
                guard inFlightConnect == nil else {
                    emit(.connecting)
                    return
                }
                reconnectTask?.cancel()
                emit(.reconnecting)
                reconnectTask = makeReconnectTask()
            } else if reconnectTask == nil,
                      desiredSubscriptions.contains(where: { !isActiveOnCurrentSession($0) }) {
                // Resume any subscription re-creation that was interrupted by
                // the offline transition while the socket itself stayed up.
                reconnectAttempts = 0
                reconnectTask = makeReconnectTask()
            }
        }
    }

    private func openConnection(
        to url: URL,
        resetReconnectAttempts: Bool,
        timeout: Duration
    ) async throws {
        guard !Task.isCancelled, shouldReconnect else {
            throw HelixError.networkError("EventSub disconnected")
        }
        if sessionID != nil {
            return
        }
        logger.info("🔌 EventSub: connecting to \(url.host() ?? "unknown host", privacy: .public)")
        let task = socketFactory(url)
        webSocketTask = task
        task.resume()
        if resetReconnectAttempts {
            reconnectAttempts = 0
        }
        startReceiveLoop(for: task)

        do {
            try await waitForWelcome(for: task, timeout: timeout)
        } catch {
            cleanupFailedConnection(task: task, error: error)
            throw error
        }
    }

    /// Closes the connection and stops reconnecting.
    ///
    /// By default the client remembers its subscriptions and re-creates them
    /// on the next ``connect(timeout:)``, which suits an app going to the
    /// background. Pass `forgettingSubscriptions: true` when the user signs
    /// out or switches accounts, so the next session doesn't re-create the
    /// previous user's subscriptions. Twitch removes a WebSocket session's
    /// subscriptions when the session closes, so nothing is deleted on
    /// Twitch's side. A `subscribe()` still in flight then throws, and chat
    /// rooms joined earlier receive nothing more; leave them and join again.
    public func disconnect(forgettingSubscriptions: Bool = false) async {
        logger.info("🔌 EventSub: disconnecting")
        if forgettingSubscriptions {
            subscriptionGeneration &+= 1
            desiredSubscriptions.removeAll()
            desiredSubscriptionsByID.removeAll()
            chatRoomClaims.removeAll()
            chatRoomCreatedSubscriptions.removeAll()
            chatRoomInFlightCreates.removeAll()
        }
        shouldReconnect = false
        inFlightConnect?.cancel()
        inFlightConnect = nil
        isConnecting = false
        reconnectTask?.cancel()
        reconnectTask = nil
        pathMonitorTask?.cancel()
        pathMonitorTask = nil
        pathMonitor.cancel()
        // Nothing reports the path until the next connect() restarts the
        // monitor, so a stale "offline" mustn't park that connect's reconnects.
        isNetworkAvailable = true
        emit(.disconnected)
        cancelReceiveTasks()
        keepaliveTask?.cancel()
        keepaliveTask = nil
        keepaliveDeadline = nil
        pendingReconnectTask?.cancel(with: .normalClosure, reason: nil)
        pendingReconnectTask = nil
        webSocketTask?.cancel(with: .normalClosure, reason: nil)
        webSocketTask = nil
        sessionID = nil
        activeSubscriptionsByID.removeAll()
        confirmedSessionSubscriptions.removeAll()
        pendingSubscriptionDeletes.removeAll()
        clearSeenMessageIDs()
        welcomeContinuation?.resume(throwing: HelixError.networkError("EventSub disconnected"))
        welcomeContinuation = nil
    }

    /// Creates a subscription on the current session, connecting first if
    /// needed, and re-creates it after every reconnect until you unsubscribe.
    @discardableResult
    public func subscribe(_ subscription: EventSubSubscription) async throws -> EventSubSubscriptionRecord {
        let generation = subscriptionGeneration
        try await connect()
        var created = try await createSubscription(subscription)
        // The session changed while the request was in flight, and a new one
        // is up. Its resubscribe round didn't know about this subscription
        // (it wasn't desired yet), so create it there too.
        while !created.onCurrentSession, sessionID != nil, generation == subscriptionGeneration {
            do {
                created = try await createSubscription(subscription)
            } catch HelixError.conflict {
                // Already live on this session (with or without an id in the 409 body);
                // createSubscription recorded its active status on the current session.
                break
            }
        }
        guard generation == subscriptionGeneration else {
            // disconnect(forgettingSubscriptions:) ran meanwhile; the record
            // belongs to the closed session, so don't carry it forward.
            activeSubscriptionsByID[created.record.id] = nil
            throw HelixError.networkError("EventSub disconnected while subscribing")
        }
        // Desired even when there's no session right now (the socket dropped
        // or disconnect() ran during the request): the next resubscribe
        // round, on reconnect or connect(), creates it.
        desiredSubscriptions.insert(subscription)
        desiredSubscriptionsByID[created.record.id] = subscription
        return created.record
    }

    @discardableResult
    public func subscribe(type: String, version: String, condition: [String: String]) async throws -> EventSubSubscriptionRecord {
        try await subscribe(EventSubSubscription(type: type, version: version, condition: condition))
    }

    /// Deletes a subscription by id.
    ///
    /// Accepts the id `subscribe()` returned, even after reconnects have
    /// re-created the subscription under a new id: the client resolves it and
    /// deletes the live subscription. Ids the client doesn't know (for
    /// example from `fetchEventSubSubscriptionsPage`) are deleted as given.
    public func unsubscribe(id: String) async throws {
        guard let subscription = activeSubscriptionsByID[id] ?? desiredSubscriptionsByID[id] else {
            try await api.deleteEventSubSubscription(id: id)
            return
        }
        try await removeSubscription(subscription, alsoDeleting: id)
    }

    public func unsubscribe(_ subscription: EventSubSubscription) async throws {
        try await removeSubscription(subscription, alsoDeleting: nil)
    }

    /// Stops wanting `subscription` and deletes its live record(s).
    ///
    /// The subscription is forgotten before the first await, so a resubscribe
    /// round in flight deletes what it creates instead of recording it. If a
    /// delete fails, the state for the records still live on Twitch is
    /// restored so the caller can retry.
    private func removeSubscription(_ subscription: EventSubSubscription, alsoDeleting extraID: String?) async throws {
        let generation = subscriptionGeneration
        let originalSession = sessionID
        let wasDesired = desiredSubscriptions.contains(subscription)
        let wasConfirmedOnSession = confirmedSessionSubscriptions.contains(subscription)
        let subscribedIDs = desiredSubscriptionsByID.filter { $0.value == subscription }.map(\.key)
        let activeIDs = Set(activeSubscriptionsByID.filter { $0.value == subscription }.map(\.key))
        forget(subscription)

        var idsToDelete = activeIDs
        if let extraID {
            idsToDelete.insert(extraID)
        }
        // If this subscription was recovered from a 409 response that omitted
        // the existing subscription ID, resolve the live ID on the current
        // session so unsubscribe() still deletes it on Twitch.
        if activeIDs.isEmpty, wasConfirmedOnSession, let originalSession,
           let resolvedID = await resolveLiveSubscriptionID(for: subscription, on: originalSession) {
            idsToDelete.insert(resolvedID)
        }

        var failedIDs: [String] = []
        var firstError: (any Error)?
        for id in idsToDelete.sorted() {
            do {
                try await api.deleteEventSubSubscription(id: id)
            } catch HelixError.notFound {
                // Already gone, e.g. its session ended.
            } catch {
                failedIDs.append(id)
                firstError = firstError ?? error
            }
        }

        if let firstError {
            // Never resurrect a subscription across disconnect(forgettingSubscriptions: true),
            // and never restore an old session's active ids onto a newer session.
            if generation == subscriptionGeneration {
                if wasDesired {
                    desiredSubscriptions.insert(subscription)
                }
                for id in subscribedIDs {
                    desiredSubscriptionsByID[id] = subscription
                }
                if sessionID == originalSession {
                    for id in failedIDs {
                        activeSubscriptionsByID[id] = subscription
                    }
                    if wasConfirmedOnSession {
                        confirmedSessionSubscriptions.insert(subscription)
                    }
                }
            }
            throw firstError
        }
    }

    /// Looks up the server-assigned ID of a live subscription matching
    /// `subscription` on `session`. Used when a 409 Conflict omitted the ID.
    private func resolveLiveSubscriptionID(for subscription: EventSubSubscription, on session: String) async -> String? {
        do {
            for try await record in api.eventSubSubscriptions(filter: .type(subscription.type)) {
                if record.version == subscription.version,
                   record.condition == subscription.condition,
                   record.transport.sessionID == session {
                    return record.id
                }
            }
        } catch {
            logger.warning("⚠️ EventSub: couldn't resolve existing subscription ID for \(subscription.type, privacy: .public): \(error.localizedDescription, privacy: .public)")
        }
        return nil
    }

    /// Extracts an existing subscription ID from a 409 Conflict body, either
    /// from the explicit `id` field or from a UUID embedded in `message`.
    private static func conflictSubscriptionID(from error: TwitchAPIError) -> String? {
        if let id = error.id, !id.isEmpty {
            return id
        }
        let pattern = /[0-9a-fA-F]{8}-[0-9a-fA-F]{4}-[0-9a-fA-F]{4}-[0-9a-fA-F]{4}-[0-9a-fA-F]{12}/
        if let match = error.message.firstMatch(of: pattern) {
            return String(match.0)
        }
        return nil
    }

    /// Removes every local record of `subscription`, so reconnects no longer
    /// re-create it.
    private func forget(_ subscription: EventSubSubscription) {
        desiredSubscriptions.remove(subscription)
        desiredSubscriptionsByID = desiredSubscriptionsByID.filter { $0.value != subscription }
        activeSubscriptionsByID = activeSubscriptionsByID.filter { $0.value != subscription }
        confirmedSessionSubscriptions.remove(subscription)
    }

    /// Twitch has already deleted a revoked subscription, and the reasons it
    /// revokes one (authorization revoked, user removed, version removed, …)
    /// mean re-creating it would only fail. Forget it so reconnects don't try.
    private func forgetRevokedSubscription(_ revocation: EventSubRevocation) {
        let subscription = activeSubscriptionsByID[revocation.id]
            ?? desiredSubscriptionsByID[revocation.id]
            ?? desiredSubscriptions.first {
                $0.type == revocation.type && $0.version == revocation.version && $0.condition == revocation.condition
            }
        activeSubscriptionsByID.removeValue(forKey: revocation.id)
        if let subscription {
            forget(subscription)
        }
    }

    /// Creates `subscription` on the current session and records it as
    /// active there.
    ///
    /// `onCurrentSession` is `false` when the session changed while the
    /// request was in flight. The record then belongs to a session that has
    /// ended or been replaced, so it isn't recorded as active, and the caller
    /// must make sure the subscription is created on the current session.
    ///
    /// On a 409, Twitch names the existing subscription in the error body;
    /// its id is recorded as active so it can be unsubscribed later.
    private func createSubscription(
        _ subscription: EventSubSubscription
    ) async throws -> (record: EventSubSubscriptionRecord, onCurrentSession: Bool) {
        guard let session = sessionID else {
            logger.error("❌ EventSub: no session ID — can't subscribe")
            throw HelixError.badRequest(
                TwitchAPIError.fallback(status: 400, message: "No EventSub session: it ended before the subscription was created")
            )
        }
        logger.info("📡 EventSub: subscribing to \(subscription.type, privacy: .public) v\(subscription.version, privacy: .public) with session \(session)")
        let record: EventSubSubscriptionRecord
        do {
            record = try await api.createEventSubSubscription(
                type: subscription.type,
                version: subscription.version,
                condition: subscription.condition,
                sessionID: session,
                isBatchingEnabled: subscription.isBatchingEnabled
            )
        } catch HelixError.conflict(let apiError) {
            if sessionID == session {
                if let id = Self.conflictSubscriptionID(from: apiError) {
                    activeSubscriptionsByID[id] = subscription
                }
                confirmedSessionSubscriptions.insert(subscription)
            }
            throw HelixError.conflict(apiError)
        }
        guard sessionID == session else {
            logger.warning("⚠️ EventSub: session changed while subscribing to \(subscription.type, privacy: .public)")
            return (record, false)
        }
        activeSubscriptionsByID[record.id] = subscription
        confirmedSessionSubscriptions.insert(subscription)
        logger.info("✅ EventSub: subscribed to \(subscription.type, privacy: .public)")
        return (record, true)
    }

    // MARK: - Receive Loop

    private func startReceiveLoop(for task: any EventSubWebSocket) {
        logger.info("🔵 EventSub: starting receive loop")
        // `as AnyObject` is redundant at runtime (the protocol is
        // class-constrained) but keeps ObjectIdentifier's AnyObject
        // initializer resolving against the existential on older compilers.
        let taskID = ObjectIdentifier(task as AnyObject)
        receiveTasks[taskID]?.cancel()
        receiveTasks[taskID] = Task { [weak self, weak task] in
            // Re-acquire self per message: receive() can suspend for the whole
            // life of the socket, and holding the client across that await
            // would keep it alive forever (deinit unreachable). The strong
            // reference exists only while one message is dispatched.
            while !Task.isCancelled {
                guard let task else { return }
                do {
                    let message = try await task.receive()
                    guard !Task.isCancelled else { return }
                    guard let self else { return }
                    await self.handleMessage(message, from: task)
                } catch {
                    logger.error("❌ EventSub: receive error: \(error.localizedDescription, privacy: .public)")
                    await self?.receiveLoopDidEnd(for: task, error: error)
                    return
                }
            }
        }
    }

    private func receiveLoopDidEnd(for task: any EventSubWebSocket, error: any Error) {
        receiveTasks.removeValue(forKey: ObjectIdentifier(task as AnyObject))
        guard !Task.isCancelled else { return }
        if pendingReconnectTask === task {
            // The candidate socket in a `session_reconnect` handoff failed before
            // welcoming. Resume the welcome wait so `reconnectTo` handles cleanup
            // and fallback once instead of double-disconnecting.
            pendingReconnectTask = nil
            welcomeContinuation?.resume(throwing: error)
            welcomeContinuation = nil
            return
        }
        guard webSocketTask === task else { return }
        // Twitch close code 4003 ("connection unused") fires when a socket sits
        // open ~10s with zero subscriptions. Reconnecting with no subscriptions
        // would loop every 10s forever; park cleanly in `.disconnected` instead.
        if task.closeCode.rawValue == 4003, desiredSubscriptions.isEmpty {
            logger.info("🔌 EventSub: closed with 4003 (connection unused) and no desired subscriptions; staying disconnected")
            shouldReconnect = false
            handleDisconnect()
            emit(.disconnected)
            return
        }
        handleDisconnect()
    }

    private func handleMessage(_ message: URLSessionWebSocketTask.Message, from task: any EventSubWebSocket) {
        // Reject frames buffered on a socket that has already been disconnected
        // or superseded. During a `session_reconnect` handoff, both the active
        // socket (`webSocketTask`) and the incoming candidate (`pendingReconnectTask`)
        // are allowed to deliver frames.
        guard webSocketTask === task || pendingReconnectTask === task else { return }

        guard case .string(let text) = message,
              let data = text.data(using: .utf8) else {
            logger.warning("⚠️ EventSub: received non-string message")
            return
        }

        let envelope: EventSubEnvelope
        do {
            envelope = try messageDecoder.decode(EventSubEnvelope.self, from: data)
        } catch {
            // Error description is key paths only (safe to force public); the
            // raw payload prefix can carry user chat content, so keep it redacted.
            logger.warning("⚠️ EventSub: failed to decode message: \(eventSubDecodingErrorDescription(error), privacy: .public); JSON prefix: \(text.prefix(200), privacy: .private)")
            return
        }

        // Don't let periodic keepalives crowd notification IDs out of the dedup cache.
        if envelope.metadata.messageType != "session_keepalive" {
            guard rememberMessageID(envelope.metadata.messageID) else {
                logger.debug("EventSub: ignoring duplicate message \(envelope.metadata.messageID)")
                return
            }
        }

        switch envelope.metadata.messageType {
        case "session_welcome":
            guard let newSessionID = envelope.payload.session?.id, !newSessionID.isEmpty else {
                logger.warning("⚠️ EventSub: ignoring session_welcome without a session ID")
                return
            }
            if pendingReconnectTask === task {
                let previousTask = webSocketTask
                webSocketTask = task
                pendingReconnectTask = nil
                if let previousTask, previousTask !== task {
                    previousTask.cancel(with: .normalClosure, reason: nil)
                    cancelReceiveTask(for: previousTask)
                }
            } else if webSocketTask !== task {
                return
            }
            sessionID = newSessionID
            keepaliveTimeout = max(1, envelope.payload.session?.keepaliveTimeoutSeconds ?? 10)
            // A new session ends the outage: the next one gets a full ladder.
            reconnectAttempts = 0
            logger.info("🟢 EventSub: session_welcome — id=\(newSessionID), keepalive=\(self.keepaliveTimeout)s")
            updateKeepaliveDeadline()
            emit(.connected)
            // Resume connect() — caller was waiting for session ID
            welcomeContinuation?.resume()
            welcomeContinuation = nil

        case "session_keepalive":
            guard webSocketTask === task else { return }
            updateKeepaliveDeadline()

        case "notification":
            if webSocketTask === task {
                updateKeepaliveDeadline()
            }
            let subType = envelope.metadata.subscriptionType ?? "unknown"
            logger.debug("EventSub notification: \(subType, privacy: .public)")
            let event = parseNotificationEvent(type: subType, envelopeData: data)
            eventBroadcaster.yield(RoutedEvent(
                notification: EventSubNotification(event: event, metadata: Self.metadata(for: envelope)),
                condition: envelope.payload.subscription?.condition ?? [:]
            ))

        case "session_reconnect":
            if webSocketTask === task,
               let newURL = envelope.payload.session?.reconnectURL,
               let url = URL(string: newURL) {
                guard Self.isTrustedReconnectURL(url) else {
                    // Only Twitch's own hosts get the session (and its
                    // subscriptions' events). Fall back to a fresh connection
                    // on the normal ladder, as for a failed handoff.
                    logger.error("❌ EventSub: ignoring session_reconnect to untrusted URL (host \(url.host() ?? "none", privacy: .public)); reconnecting normally")
                    handleDisconnect()
                    return
                }
                reconnectTask?.cancel()
                nextReconnectTaskID &+= 1
                let taskID = nextReconnectTaskID
                activeReconnectTaskID = taskID
                // [weak self] like every other stored task: a strong capture here
                // would pin the client between task creation and completion even
                // after the last external reference is dropped.
                reconnectTask = Task { [weak self] in
                    defer {
                        Task { [weak self] in
                            await self?.clearFinishedReconnectTask(id: taskID)
                        }
                    }
                    await self?.reconnectTo(url, replacing: task)
                }
            }

        case "revocation":
            if let revocation = envelope.payload.subscription {
                forgetRevokedSubscription(revocation)
                eventBroadcaster.yield(RoutedEvent(
                    notification: EventSubNotification(event: .revocation(revocation), metadata: Self.metadata(for: envelope)),
                    condition: revocation.condition
                ))
            }

        default:
            break
        }
    }

    /// Whether a `session_reconnect` URL may be followed: `wss` to
    /// `twitch.tv` or one of its subdomains.
    static func isTrustedReconnectURL(_ url: URL) -> Bool {
        guard url.scheme?.lowercased() == "wss", let host = url.host()?.lowercased() else {
            return false
        }
        return host == "twitch.tv" || host.hasSuffix(".twitch.tv")
    }

    /// Twitch's metadata for a notification or revocation message.
    static func metadata(for envelope: EventSubEnvelope) -> EventSubMetadata {
        let subscription = envelope.payload.subscription
        return EventSubMetadata(
            messageID: envelope.metadata.messageID,
            messageTimestamp: envelope.metadata.messageTimestamp,
            subscriptionID: subscription?.id ?? "",
            subscriptionType: subscription?.type ?? envelope.metadata.subscriptionType ?? "",
            subscriptionVersion: subscription?.version ?? envelope.metadata.subscriptionVersion ?? "",
            condition: subscription?.condition ?? [:]
        )
    }

    private func parseNotificationEvent(type: String, envelopeData: Data) -> EventSubEvent {
        EventSubEvent.decodeNotification(type: type, envelope: envelopeData, decoder: messageDecoder)
    }

    // MARK: - Keepalive

    private func updateKeepaliveDeadline() {
        keepaliveDeadline = ContinuousClock().now.advanced(by: .seconds(keepaliveTimeout + 5))
        guard keepaliveTask == nil else { return }

        // The watchdog loop lives in the Task closure — not in an
        // actor-isolated method — so the client is re-acquired per step and
        // never held across the sleep. (A `guard let self` wrapping the whole
        // loop would pin the client alive for the watchdog's entire life,
        // making deinit unreachable.) Each decision is computed on the actor
        // via optional chaining, so no strong binding outlives that one call.
        keepaliveTask = Task { [weak self] in
            while !Task.isCancelled {
                guard let step = await self?.keepaliveWatchdogStep() else { return }
                switch step {
                case .sleep(let deadline):
                    try? await ContinuousClock().sleep(until: deadline)
                case .stop:
                    return
                }
            }
        }
    }

    /// One decision of the keepalive watchdog. `.sleep` when the deadline is
    /// still ahead; `.stop` when the watchdog has handled expiry or observed
    /// a nil deadline and exited. Expiry and `handleDisconnect()` execute in
    /// the same actor turn so a late keepalive cannot race between them.
    private enum KeepaliveStep: Sendable {
        case sleep(until: ContinuousClock.Instant)
        case stop
    }

    /// Computed on the actor so the watchdog Task reads a consistent deadline.
    private func keepaliveWatchdogStep() -> KeepaliveStep {
        guard !Task.isCancelled else { return .stop }
        guard let deadline = keepaliveDeadline else {
            keepaliveTask = nil
            return .stop
        }
        if ContinuousClock().now < deadline {
            return .sleep(until: deadline)
        }
        keepaliveTask = nil
        handleDisconnect()
        return .stop
    }

    // MARK: - Reconnection

    private func reconnectTo(_ url: URL, replacing oldTask: any EventSubWebSocket) async {
        guard shouldReconnect, webSocketTask === oldTask else { return }
        if let previousPending = pendingReconnectTask {
            previousPending.cancel(with: .goingAway, reason: nil)
            cancelReceiveTask(for: previousPending)
            pendingReconnectTask = nil
        }

        let newTask = socketFactory(url)
        pendingReconnectTask = newTask
        newTask.resume()
        startReceiveLoop(for: newTask)

        do {
            try await waitForWelcome(for: newTask, timeout: .seconds(15))
            // `handleMessage` already cancelled `oldTask` and its receive task
            // when `newTask`'s `session_welcome` arrived and swapped `webSocketTask`.
            // If `session_reconnect` interrupted a previous resubscribe pass,
            // finish creating any desired subscriptions not yet active.
            if shouldReconnect,
               sessionID != nil,
               desiredSubscriptions.contains(where: { !isActiveOnCurrentSession($0) }) {
                await resubscribeAfterConnect()
            }
        } catch {
            newTask.cancel(with: .goingAway, reason: nil)
            cancelReceiveTask(for: newTask)
            if pendingReconnectTask === newTask {
                pendingReconnectTask = nil
            }
            // Only fall back to the ladder if we were not cancelled/disconnected
            // and `oldTask` is still the live socket this handoff was replacing.
            guard !Task.isCancelled, shouldReconnect, webSocketTask === oldTask else { return }
            handleDisconnect()
        }
    }

    private func handleDisconnect() {
        logger.warning("⚠️ EventSub: disconnected")
        cancelReceiveTasks()
        keepaliveTask?.cancel()
        keepaliveTask = nil
        keepaliveDeadline = nil
        pendingReconnectTask?.cancel(with: .goingAway, reason: nil)
        pendingReconnectTask = nil
        webSocketTask?.cancel(with: .goingAway, reason: nil)
        webSocketTask = nil
        sessionID = nil
        activeSubscriptionsByID.removeAll()
        confirmedSessionSubscriptions.removeAll()
        pendingSubscriptionDeletes.removeAll()
        // Deliberately NOT clearing seenMessageIDs: Twitch replays
        // notifications across reconnects within its redelivery window, and
        // wiping the cache here would let every replay through as a duplicate
        // event. The cache is bounded (4,096 ids), so surviving reconnects
        // costs nothing; only an explicit disconnect() tears it down.

        // If connect() is still waiting for session_welcome, fail it
        welcomeContinuation?.resume(throwing: HelixError.networkError("WebSocket disconnected before session_welcome"))
        welcomeContinuation = nil

        guard shouldReconnect else { return }
        if isNetworkAvailable {
            emit(.reconnecting)
            reconnectTask?.cancel()
            reconnectTask = makeReconnectTask()
        } else {
            emit(.waitingForNetwork)   // parked; handlePathStatus(.satisfied) will resume
        }
    }

    /// The reconnect ladder as a loop living in the Task closure — not in an
    /// actor-isolated method — for the same two reasons as the keepalive
    /// watchdog: a `Task { await attemptReconnect() }` would pin the client
    /// alive for the entire ladder (backoff sleeps included), making deinit
    /// unreachable while a reconnect is pending; and recursing on failure
    /// (the previous shape) grew an async frame per attempt, unbounded for
    /// live channels, which retry forever. Self is re-acquired per step and
    /// never held across the backoff sleep.
    private func makeReconnectTask() -> Task<Void, Never> {
        nextReconnectTaskID &+= 1
        let taskID = nextReconnectTaskID
        activeReconnectTaskID = taskID
        return Task { [weak self] in
            defer {
                Task { [weak self] in
                    await self?.clearFinishedReconnectTask(id: taskID)
                }
            }
            while !Task.isCancelled {
                guard let delay = await self?.nextReconnectDelay() else { return }
                try? await Task.sleep(for: delay)
                guard !Task.isCancelled else { return }
                guard let finished = await self?.performReconnectAttempt() else { return }
                if finished { return }
            }
        }
    }

    private func clearFinishedReconnectTask(id: UInt64) {
        if activeReconnectTaskID == id {
            reconnectTask = nil
        }
    }

    /// Evaluates the reconnect gates and backoff ladder for the next attempt.
    /// Returns the delay to sleep before attempting, or `nil` to park/stop.
    private func nextReconnectDelay() async -> Duration? {
        guard !Task.isCancelled, shouldReconnect else { return nil }
        guard isNetworkAvailable else { emit(.waitingForNetwork); return nil }  // park

        let keepReconnecting = await shouldKeepReconnecting()
        // Re-check after suspension: connect(), disconnect(), or a path change
        // may have cancelled this ladder while `shouldKeepReconnecting` ran.
        guard !Task.isCancelled, shouldReconnect else { return nil }
        reconnectAttempts += 1
        let decision = reconnectDecision(
            networkAvailable: isNetworkAvailable,
            shouldReconnect: shouldReconnect,
            shouldKeepReconnecting: keepReconnecting,
            attempt: reconnectAttempts
        )
        switch decision.action {
        case .attempt(let delay):
            return delay
        case .park(.attemptsExhausted) where sessionID != nil:
            // Connected, but re-creating subscriptions kept failing
            // transiently. The socket still works, so stop retrying without
            // reporting a disconnect that didn't happen; the subscriptions
            // that are still missing are re-created on the next reconnect.
            logger.warning("⚠️ EventSub: giving up re-creating subscriptions on this session")
            return nil
        case .park(.attemptsExhausted):
            // Terminal-state contract: the ladder is giving up, so the
            // connectionState stream must not end on a stale `.reconnecting`
            // — consumers drive "Reconnecting…" UI off that value and would
            // show it forever. `.disconnected` is honest: nothing further
            // happens without outside help (a network drop-and-restore resets
            // the ladder via handlePathStatus, or the caller reconnects).
            emit(.disconnected)
            return nil
        case .park:
            // stopRequested / networkUnavailable are handled by the guards
            // above before the decision is computed; if one slips through,
            // parking silently matches those guards' behavior.
            return nil
        }
    }

    /// One post-backoff connection attempt. Returns `true` when the ladder
    /// should stop looping — either the connection (and resubscribe) succeeded
    /// or the client no longer wants to reconnect — and `false` to retry.
    private func performReconnectAttempt() async -> Bool {
        guard shouldReconnect, !Task.isCancelled else { return true }

        do {
            try await openConnection(to: Self.websocketURL, resetReconnectAttempts: false, timeout: .seconds(15))
            try await resubscribeAll()
            reconnectAttempts = 0
            return true
        } catch {
            return false
        }
    }

    private func waitForWelcome(for task: (any EventSubWebSocket)? = nil) async throws {
        // Cancellation-aware: connect()'s timeout works by cancelling this
        // wait via the task group, and the group must then AWAIT the cancelled
        // child — a continuation that ignores cancellation would block the
        // group until a socket error or late welcome arrived (potentially
        // minutes past the deadline).
        nextWelcomeWaitID &+= 1
        let waitID = nextWelcomeWaitID
        return try await withTaskCancellationHandler {
            try await withCheckedThrowingContinuation { (continuation: CheckedContinuation<Void, Error>) in
                // Already cancelled? Then onCancel has ALREADY run — it fires
                // immediately for an already-cancelled task, before this body
                // — and found nothing to resume (our id wasn't stored yet), so
                // parking here would hang forever. Resume right away, and
                // crucially WITHOUT superseding a newer attempt's parked wait:
                // a dead wait has no business tearing down a live one.
                if Task.isCancelled {
                    continuation.resume(throwing: CancellationError())
                    return
                }
                // `session_welcome` may arrive on `task` between `task.resume()`
                // and this child task parking on `welcomeContinuation`. If the
                // socket has already welcomed, succeed immediately instead of
                // waiting for a second welcome until the timeout expires.
                if let task, webSocketTask === task, sessionID != nil {
                    continuation.resume()
                    return
                }
                welcomeContinuation?.resume(throwing: HelixError.networkError("Superseded EventSub connection attempt"))
                welcomeContinuation = continuation
                welcomeWaitID = waitID
                // Cancellation landing after the check above is covered by
                // onCancel: its hop onto the actor can only run once this
                // synchronous body has finished, i.e. with our continuation
                // stored under our id. Re-check anyway as belt-and-braces —
                // cancelWelcomeWait's guards make a second call a no-op, so
                // double-resume is impossible.
                if Task.isCancelled {
                    cancelWelcomeWait(id: waitID)
                }
            }
        } onCancel: {
            // Nonisolated — hop to the actor. If this wait already resumed
            // (welcome arrived, disconnect, or a superseding attempt), the
            // identity + presence guards in cancelWelcomeWait make it a no-op.
            Task { await self.cancelWelcomeWait(id: waitID) }
        }
    }

    /// Resumes the parked welcome wait with `CancellationError`, but only if
    /// it is still the wait identified by `id` and still parked. Every other
    /// resume site nils `welcomeContinuation` after resuming, so a late or
    /// stale cancellation falls through both guards harmlessly.
    private func cancelWelcomeWait(id: UInt64) {
        guard id == welcomeWaitID, let continuation = welcomeContinuation else { return }
        welcomeContinuation = nil
        continuation.resume(throwing: CancellationError())
    }

    private func waitForWelcome(for task: (any EventSubWebSocket)? = nil, timeout: Duration) async throws {
        try await withThrowingTaskGroup(of: Void.self) { group in
            group.addTask { try await self.waitForWelcome(for: task) }
            group.addTask {
                try await Task.sleep(for: timeout)
                throw HelixError.networkError("Timed out waiting for EventSub session_welcome")
            }
            defer { group.cancelAll() }
            try await group.next()
        }
    }

    private func cleanupFailedConnection(task: any EventSubWebSocket, error: any Error) {
        task.cancel(with: .goingAway, reason: nil)
        cancelReceiveTask(for: task)
        // Only tear down shared connection state if `task` is still the active
        // socket — a cancelled attempt must never kill a newer connect()'s
        // receive loop, session, keepalive watchdog, or welcome continuation.
        guard webSocketTask === task else { return }
        keepaliveTask?.cancel()
        keepaliveTask = nil
        keepaliveDeadline = nil
        webSocketTask = nil
        sessionID = nil
        // seenMessageIDs survives here for the same reason as in
        // handleDisconnect(): a failed attempt is usually followed by a
        // reconnect, and Twitch may replay notifications across it.
        welcomeContinuation?.resume(throwing: error)
        welcomeContinuation = nil
    }

    /// Records a message id in the dedup cache, returning `false` for
    /// duplicates. The cache spans reconnects (see `maxSeenMessageIDs`) and
    /// uses a sliding head index for amortized O(1) eviction.
    private func rememberMessageID(_ messageID: String) -> Bool {
        let insertResult = seenMessageIDs.insert(messageID)
        guard insertResult.inserted else {
            return false
        }

        seenMessageIDOrder.append(messageID)
        let activeCount = seenMessageIDOrder.count - seenMessageIDHead
        if activeCount > Self.maxSeenMessageIDs {
            let staleMessageID = seenMessageIDOrder[seenMessageIDHead]
            seenMessageIDs.remove(staleMessageID)
            seenMessageIDHead += 1
            if seenMessageIDHead >= Self.maxSeenMessageIDs {
                seenMessageIDOrder.removeFirst(seenMessageIDHead)
                seenMessageIDHead = 0
            }
        }
        return true
    }

    private func clearSeenMessageIDs() {
        seenMessageIDs.removeAll(keepingCapacity: true)
        seenMessageIDOrder.removeAll(keepingCapacity: true)
        seenMessageIDHead = 0
    }

    /// Re-creates every desired subscription on the current (fresh) session.
    /// Only called from `performReconnectAttempt()`, after `openConnection`
    /// has succeeded — so `sessionID` is set and `activeSubscriptionsByID`
    /// holds only subscriptions created on THIS session (`handleDisconnect()`
    /// cleared everything belonging to the dead one).
    ///
    /// A subscription Twitch rejects outright (see
    /// `isPermanentSubscriptionFailure`) is dropped and reported as
    /// `.subscriptionFailed`, and the round continues with the rest. Failures
    /// that affect every subscription alike (transport, 5xx, rate limits, an
    /// invalid token, the session ending) abort the round so the ladder
    /// retries it.
    private func resubscribeAll() async throws {
        try await retryPendingSubscriptionDeletes()
        // Skip anything already active: `createSubscription` records each
        // success immediately, so entries present here were created on the
        // current session by an earlier pass of this loop. Wiping the map and
        // re-creating everything (the previous shape) meant a mid-loop failure
        // retried already-created subscriptions next round — Twitch answers
        // those duplicates with 409s, wedging the ladder forever.
        for subscription in desiredSubscriptions where !isActiveOnCurrentSession(subscription) {
            // The socket can drop mid-round; don't let createSubscription's
            // "no session" error read as a rejection of this subscription.
            guard let session = sessionID else {
                throw HelixError.networkError("EventSub session ended during resubscribe")
            }
            let created: (record: EventSubSubscriptionRecord, onCurrentSession: Bool)
            do {
                created = try await createSubscription(subscription)
            } catch HelixError.conflict(let apiError) {
                // 409 conflict: the subscription already exists on this
                // session (e.g. a previous pass created it but we lost the
                // response). It is live server-side, so treat it as
                // already-subscribed rather than failing the whole round.
                // createSubscription recorded any id Twitch named in the 409.
                logger.warning("⚠️ EventSub: \(subscription.type, privacy: .public) already subscribed on this session (409) — continuing")
                // Unsubscribed while the create was in flight: delete it.
                if sessionID == session, !desiredSubscriptions.contains(subscription) {
                    let resolvedID: String?
                    if let directID = Self.conflictSubscriptionID(from: apiError) {
                        resolvedID = directID
                    } else {
                        resolvedID = await resolveLiveSubscriptionID(for: subscription, on: session)
                    }
                    if let resolvedID, sessionID == session {
                        pendingSubscriptionDeletes.insert(resolvedID)
                        try await retryPendingSubscriptionDeletes()
                    }
                }
                continue
            } catch let error as HelixError where Self.isPermanentSubscriptionFailure(error) {
                // A rejection that raced a session change may be about the old
                // session, not this subscription: let the ladder retry it.
                guard sessionID == session else { throw error }
                // Unsubscribed while the create was in flight: nothing to report.
                guard desiredSubscriptions.contains(subscription) else { continue }
                logger.error("❌ EventSub: Twitch rejected \(subscription.type, privacy: .public) on resubscribe; dropping it: \(error.localizedDescription, privacy: .public)")
                forget(subscription)
                eventBroadcaster.yield(RoutedEvent(
                    notification: EventSubNotification(event: .subscriptionFailed(subscription, error), metadata: nil),
                    condition: subscription.condition
                ))
                continue
            }
            // The session changed mid-request: the record belongs to the old
            // one and wasn't recorded. Let the ladder run the round again.
            guard created.onCurrentSession else {
                throw HelixError.networkError("EventSub session changed during resubscribe")
            }
            // Reentrancy check: unsubscribe() may have run while the
            // create above was in flight (the actor suspends at every
            // await). Writing the record back would resurrect the
            // subscription locally and leak it live on Twitch's side —
            // undo the create instead of recording it.
            guard desiredSubscriptions.contains(subscription) else {
                pendingSubscriptionDeletes.insert(created.record.id)
                try await retryPendingSubscriptionDeletes()
                continue
            }
        }
    }

    /// Re-creates desired subscriptions on a session opened by `connect()`.
    /// A transient failure hands the remaining work to the reconnect ladder,
    /// which re-runs `resubscribeAll()` against the live session (its
    /// `openConnection` returns early while a session exists) with backoff.
    private func resubscribeAfterConnect() async {
        do {
            try await resubscribeAll()
        } catch {
            guard shouldReconnect, !(error is CancellationError) else { return }
            logger.warning("⚠️ EventSub: re-creating subscriptions after connect failed (\(error.localizedDescription, privacy: .public)); retrying")
            reconnectTask?.cancel()
            reconnectTask = makeReconnectTask()
        }
    }

    /// Whether Twitch rejected one subscription in a way retrying can't fix:
    /// an invalid or retired type, version, or condition (400/422), a missing
    /// scope or authorization for it (401/403), or a user that no longer
    /// exists (404). An invalid-token 401 and a 400 about the WebSocket
    /// session concern every subscription, so the ladder retries those.
    static func isPermanentSubscriptionFailure(_ error: HelixError) -> Bool {
        switch error {
        case .badRequest(let apiError):
            !apiError.message.lowercased().contains("session")
        case .forbidden, .notFound, .unprocessable:
            true
        case .unauthorized(let apiError):
            !HelixClient.isTokenRejection(apiError)
        default:
            false
        }
    }

    /// Keep failed deletions addressable and retry them on the reconnect ladder.
    private func retryPendingSubscriptionDeletes() async throws {
        for id in pendingSubscriptionDeletes {
            do {
                try await api.deleteEventSubSubscription(id: id)
            } catch HelixError.notFound {
                // Twitch has already removed it.
            }
            pendingSubscriptionDeletes.remove(id)
            activeSubscriptionsByID.removeValue(forKey: id)
        }
    }

    private func cancelReceiveTask(for task: any EventSubWebSocket) {
        receiveTasks.removeValue(forKey: ObjectIdentifier(task as AnyObject))?.cancel()
    }

    private func cancelReceiveTasks() {
        for task in receiveTasks.values {
            task.cancel()
        }
        receiveTasks.removeAll()
    }
}
