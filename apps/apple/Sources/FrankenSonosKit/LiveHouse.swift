import Foundation

/// Local invalidations, never native revisions that authorize a write. Every
/// view retains them so bufferingNewest cannot hide a missed catalog event.
struct NativeCatalogRevisions: Sendable, Equatable {
    private var sequence: UInt64 = 0
    private var allFavorites: UInt64 = 0, allPlaylists: UInt64 = 0
    private var favorites: [String: UInt64] = [:], playlists: [String: UInt64] = [:]

    mutating func invalidate(household: String?, favorites changedFavorites: Bool,
                             playlists changedPlaylists: Bool, zones: [Zone]?) {
        guard changedFavorites || changedPlaylists else { return }
        sequence &+= 1
        let household = household.flatMap { name in
            zones?.contains(where: { $0.household == name }) == true ? name : nil
        }
        // Unknown scopes invalidate all catalogs. Historical scopes stay
        // bounded even when the daemon sees a succession of different houses.
        if changedFavorites {
            if let household, favorites[household] != nil || favorites.count < 256 {
                favorites[household] = sequence
            } else { allFavorites = sequence; favorites.removeAll() }
        }
        if changedPlaylists {
            if let household, playlists[household] != nil || playlists.count < 256 {
                playlists[household] = sequence
            } else { allPlaylists = sequence; playlists.removeAll() }
        }
    }

    func favoritesChanged(in household: String, since previous: Self) -> Bool {
        allFavorites != previous.allFavorites || favorites[household] != previous.favorites[household]
    }
    func playlistsChanged(in household: String, since previous: Self) -> Bool {
        allPlaylists != previous.allPlaylists || playlists[household] != previous.playlists[household]
    }
}

/// Every update is a complete view. A slow UI may skip intermediate display
/// states, but cannot lose a delta required to reconstruct the latest one.
public struct LiveHouseView: Sendable {
    public enum Phase: String, Sendable { case suspended, connecting, refreshing, live, retrying }
    public let snapshot: HouseSnapshot?
    public let phase: Phase
    public let problem: String?
    /// Connection health is distinct from an individual speaker's availability.
    public let isConnected: Bool
    /// Settled observations, excluding known invalidations and in-flight reads.
    public let freshRooms: Set<RoomID>
    /// Coalesced invalidations of data not represented by room playback, such
    /// as saved scenes, schedules, sleep timers and queue edits. Not a command ACK.
    public let panelRevision: UInt64
    let catalogs: NativeCatalogRevisions
    /// Unsent consent and obsolete reads retire immediately. Visible catalog
    /// reloads wait for this fixed coalescing deadline.
    let catalogReadRevision: UInt64

    init(snapshot: HouseSnapshot?, phase: Phase, problem: String?,
         isConnected: Bool? = nil, freshRooms: Set<RoomID>? = nil, panelRevision: UInt64 = 0,
         catalogs: NativeCatalogRevisions = .init(), catalogReadRevision: UInt64 = 0) {
        self.snapshot = snapshot; self.phase = phase; self.problem = problem
        self.panelRevision = panelRevision
        self.catalogs = catalogs; self.catalogReadRevision = catalogReadRevision
        self.isConnected = phase != .suspended && (isConnected ?? (phase == .live))
        if self.isConnected, let snapshot {
            let observed = Set(snapshot.states.keys).intersection(snapshot.stateObservedAt.keys)
                .intersection(snapshot.zones.flatMap(\.rooms)).subtracting(snapshot.failures.keys)
            self.freshRooms = (freshRooms ?? (phase == .live ? observed : [])).intersection(observed)
        } else { self.freshRooms = [] }
    }

    /// Display freshness only, never authority to skip a command's fresh reads.
    public func isFresh(for room: RoomID) -> Bool { freshRooms.contains(room) }
    public var isFresh: Bool { phase == .live && snapshot?.isComplete == true }

    /// The buffered stream may skip the intermediate stale view. A new room
    /// observation still invalidates its queue/DJ/timer, even if the same track
    /// is playing. Another room's observation must not trigger this refresh.
    func hasNewPlaybackObservation(for room: RoomID, since previous: Self?) -> Bool {
        guard isFresh(for: room) else { return false }
        guard let previous, previous.isFresh(for: room) else { return true }
        return snapshot?.stateObservedAt[room] != previous.snapshot?.stateObservedAt[room] ||
            previous.snapshot?.states[room].map { old in
                snapshot?.states[room].map { !old.samePlayback(as: $0) } ?? true
            } == true
    }
}

public enum ConnectionBannerPolicy: Sendable {
    public static func needsReconnectGrace(active: Bool, view: LiveHouseView?) -> Bool {
        active && view?.problem == nil && view?.phase != .retrying
            && (view == nil || view?.isConnected != true || view?.snapshot == nil)
    }

    public static func shouldShowBanner(active: Bool, view: LiveHouseView?, graceElapsed: Bool) -> Bool {
        guard active else { return true }
        if view?.problem != nil || view?.phase == .retrying { return true }
        if view?.snapshot?.failures.isEmpty == false { return true }
        if needsReconnectGrace(active: active, view: view) { return graceElapsed }
        return false
    }

    public static func shouldShowStaleLabels(active: Bool, view: LiveHouseView?, graceElapsed: Bool) -> Bool {
        !active || view?.problem != nil || view?.phase == .retrying || (view?.isConnected != true && graceElapsed)
    }

    public static func shouldShowDiscoveryPrompt(active: Bool, view: LiveHouseView?, selectedZone: Zone?,
                                                findingSpeakers: Bool, hasReportOrProblem: Bool,
                                                graceElapsed: Bool) -> Bool {
        findingSpeakers || hasReportOrProblem || (selectedZone == nil && (view?.snapshot != nil || view?.problem != nil || graceElapsed))
    }
}

private extension LiveHouse {
    func applyScalarDeltaIfEligible(_ body: [String: JSONValue]) -> Bool {
        guard active && connected && !full && !readingAll, let snapshot else { return false }
        guard case .string(let room) = body["room"],
              !room.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty else { return false }
        let deltaKeys = Set(body.keys).subtracting(["room", "player", "household"])
        let allowedScalarKeys: Set<String> = [
            "volume", "mute", "group_volume", "group_mute",
            "shuffle", "repeat", "play_mode", "crossfade"
        ]
        guard !deltaKeys.isEmpty && deltaKeys.isSubset(of: allowedScalarKeys) else { return false }

        let householdFilter: String? = if case .string(let h) = body["household"] { h } else { nil }
        let matchingZones = snapshot.zones.filter { zone in
            zone.members.contains(room) && (householdFilter == nil || zone.household == householdFilter)
        }
        let matches = matchingZones.map { RoomID(household: $0.household, room: room) }
        guard matches.count == 1, let targetID = matches.first, let targetZone = matchingZones.first else {
            return false
        }
        guard snapshot.failures[targetID] == nil,
              let existing = snapshot.states[targetID],
              !readingRooms.contains(targetID),
              !names.contains(room) else {
            return false
        }

        var newVolume = existing.volume
        if let value = body["volume"] {
            guard case .integer(let raw) = value, (0...100).contains(raw) else { return false }
            newVolume = Int(raw)
        }
        var newMute = existing.mute
        if let value = body["mute"] {
            guard case .bool(let flag) = value else { return false }
            newMute = flag
        }
        var newGroupVolume = existing.groupVolume
        if let value = body["group_volume"] {
            guard case .integer(let raw) = value, (0...100).contains(raw) else { return false }
            newGroupVolume = Int(raw)
        }
        var newShuffle = existing.shuffle
        if let value = body["shuffle"] {
            guard case .bool(let flag) = value else { return false }
            newShuffle = flag
        }
        var newRepeat = existing.repeat
        if let value = body["repeat"] {
            guard case .string(let mode) = value else { return false }
            newRepeat = mode
        }
        var newCrossfade = existing.crossfade
        if let value = body["crossfade"] {
            guard case .bool(let flag) = value else { return false }
            newCrossfade = flag
        }

        var updatedStates = snapshot.states
        updatedStates[targetID] = ZoneState(
            zone: existing.zone,
            transportState: existing.transportState,
            volume: newVolume,
            mute: newMute,
            groupVolume: newGroupVolume,
            track: existing.track,
            shuffle: newShuffle,
            repeat: newRepeat,
            transportStatus: existing.transportStatus,
            trackError: existing.trackError,
            crossfade: newCrossfade
        )

        if let groupVol = body["group_volume"], case .integer(let raw) = groupVol, (0...100).contains(raw) {
            let groupLevel = Int(raw)
            for member in targetZone.members {
                let memberID = RoomID(household: targetZone.household, room: member)
                if memberID != targetID, let memberState = updatedStates[memberID] {
                    updatedStates[memberID] = ZoneState(
                        zone: memberState.zone,
                        transportState: memberState.transportState,
                        volume: memberState.volume,
                        mute: memberState.mute,
                        groupVolume: groupLevel,
                        track: memberState.track,
                        shuffle: memberState.shuffle,
                        repeat: memberState.repeat,
                        transportStatus: memberState.transportStatus,
                        trackError: memberState.trackError,
                        crossfade: memberState.crossfade
                    )
                }
            }
        }

        self.snapshot = HouseSnapshot(
            zones: snapshot.zones,
            states: updatedStates,
            failures: snapshot.failures,
            observedAt: snapshot.observedAt,
            stateObservedAt: snapshot.stateObservedAt
        )
        publish(phase)
        return true
    }
}

/// One native client's read-only live session. Resume on foreground entry;
/// suspend on background entry; stop when the view/session is discarded.
/// This actor never performs, retries or acknowledges a playback command.
public actor LiveHouse {
    public nonisolated let updates: AsyncStream<LiveHouseView>
    private let output: AsyncStream<LiveHouseView>.Continuation
    private let client: DaemonClient
    private let timing: Timing
    private var active = false, stopped = false, connected = false
    private var generation: UInt64 = 0, readID: UInt64 = 0
    private var snapshot: HouseSnapshot?
    private var full = false, names = Set<String>()
    private var readingAll = false, readingRooms = Set<RoomID>()
    private var retryPending = false
    private var retryID: UInt64 = 0
    private var cursor: String?
    private var problem: String?
    private var phase: LiveHouseView.Phase = .suspended
    private var panelRevision: UInt64 = 0
    private var panelFlush: Task<Void, Never>?
    private var catalogs = NativeCatalogRevisions()
    private var catalogReadRevision: UInt64 = 0
    private var catalogFlush: Task<Void, Never>?
    private var feedDelay: Duration, readDelay: Duration
    private var feedTask: Task<Void, Never>?, readTask: Task<Void, Never>?
    private var flushTask: Task<Void, Never>?, feedRetry: Task<Void, Never>?, readRetry: Task<Void, Never>?

    struct Timing: Sendable {
        var coalesce: Duration = .milliseconds(250)
        var firstRetry: Duration = .seconds(1)
        var maxRetry: Duration = .seconds(60)
    }

    public init(client: DaemonClient, initialSnapshot: HouseSnapshot? = nil) {
        self.init(client: client, timing: Timing(), initialSnapshot: initialSnapshot)
    }
    init(client: DaemonClient, timing: Timing, initialSnapshot: HouseSnapshot? = nil) {
        self.client = client; self.timing = timing
        self.snapshot = initialSnapshot
        feedDelay = timing.firstRetry; readDelay = timing.firstRetry
        let pair = AsyncStream<LiveHouseView>.makeStream(bufferingPolicy: .bufferingNewest(1))
        updates = pair.stream; output = pair.continuation
        output.yield(LiveHouseView(snapshot: initialSnapshot, phase: .suspended, problem: nil))
        output.onTermination = { @Sendable [weak self] _ in Task { await self?.stop() } }
    }

    public func resume() {
        guard !active && !stopped else { return }
        active = true; generation &+= 1
        connected = false; problem = nil
        feedDelay = timing.firstRetry; readDelay = timing.firstRetry
        openFeed(); invalidate()
    }

    public func suspend() {
        guard !stopped else { return }
        active = false; connected = false; generation &+= 1
        feedTask?.cancel(); feedTask = nil
        flushTask?.cancel(); flushTask = nil
        panelFlush?.cancel(); panelFlush = nil
        catalogFlush?.cancel(); catalogFlush = nil
        feedRetry?.cancel(); feedRetry = nil
        cancelReadRetry()
        // Keep the read slot until its cancelled operation has drained. A
        // rapid resume must not overlap it with another four-member batch.
        readTask?.cancel()
        full = false; names.removeAll()
        publish(.suspended)
    }

    public func refresh() {
        guard active else { return }
        cancelReadRetry()
        invalidate()
    }

    public func stop() {
        guard !stopped else { return }
        suspend(); stopped = true; output.finish()
    }

    private func publish(_ phase: LiveHouseView.Phase) {
        self.phase = phase
        var fresh = Set<RoomID>()
        if active && connected && !full && !readingAll, let snapshot {
            fresh = Set(snapshot.states.keys).subtracting(readingRooms)
                .subtracting(snapshot.affected(by: names))
        }
        output.yield(LiveHouseView(snapshot: snapshot, phase: phase, problem: problem,
                                  isConnected: active && connected, freshRooms: fresh, panelRevision: panelRevision,
                                  catalogs: catalogs, catalogReadRevision: catalogReadRevision))
    }

    private func invalidateCatalogs(_ body: [String: JSONValue]? = nil) {
        let household: String?
        if case .string(let name) = body?["household"] { household = name } else { household = nil }
        let favorites: Bool, playlists: Bool
        if case .bool(let f) = body?["favorites"], case .bool(let p) = body?["playlists"] {
            favorites = f; playlists = p
        } else { favorites = true; playlists = true }
        guard favorites || playlists else { return }
        catalogs.invalidate(household: household, favorites: favorites,
                            playlists: playlists, zones: snapshot?.zones)
        publish(phase)
        guard active, catalogFlush == nil else { return }
        let token = generation, delay = timing.coalesce
        catalogFlush = Task { [weak self] in
            do {
                try await Task.sleep(for: delay)
                await self?.flushCatalogs(generation: token)
            } catch { }
        }
    }

    private func flushCatalogs(generation token: UInt64) {
        guard active && generation == token else { return }
        catalogFlush = nil; catalogReadRevision &+= 1
        publish(phase)
    }

    /// Panel invalidations need no new house snapshot. Publish one durable
    /// revision per fixed window; consumers refresh only their visible panel.
    private func invalidatePanels() {
        guard active, panelFlush == nil else { return }
        let token = generation, delay = timing.coalesce
        panelFlush = Task { [weak self] in
            do {
                try await Task.sleep(for: delay)
                await self?.flushPanels(generation: token)
            } catch { }
        }
    }

    private func flushPanels(generation token: UInt64) {
        guard active && generation == token else { return }
        panelFlush = nil; panelRevision &+= 1
        publish(phase)
    }

    private func invalidate(_ room: String? = nil) {
        guard active else { return }
        if let room, !room.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty,
           room.utf8.count <= 512, names.count < 64, !full, let snapshot,
           snapshot.zones.contains(where: { $0.members.contains(room) }) {
            // A notification is not evidence that an unavailable room can be
            // read now. Its retry stays scheduled; healthy group members and
            // namesakes in other households still receive the notification.
            if !snapshot.affected(by: [room]).isDisjoint(with: snapshot.states.keys) {
                names.insert(room)
            }
        } else { full = true; names.removeAll() }
        publish(problem == nil ? (connected ? .refreshing : .connecting) : .retrying)
        scheduleRead()
    }

    private func scheduleRead() {
        guard active, readTask == nil, flushTask == nil,
              full || retryPending || !names.isEmpty else { return }
        // An unknown topology blocks targeted reads. A room outage alone does
        // not: independent healthy updates must not wait for its retry timer.
        guard !full || readRetry == nil else { return }
        let token = generation, delay = timing.coalesce
        // A fixed first-event deadline, not a debounce that a continuous
        // stream can keep postponing. At most one read batch runs at a time.
        flushTask = Task { [weak self] in
            do {
                try await Task.sleep(for: delay)
                await self?.beginRead(generation: token)
            } catch { }
        }
    }

    private func beginRead(generation token: UInt64) {
        guard active && generation == token else { return }
        flushTask = nil
        guard readTask == nil, !full || readRetry == nil else { return }
        let all = full, retry = retryPending, requested = names, previous = snapshot
        full = false; retryPending = false; names.removeAll(); readID &+= 1
        // Retain the consumed invalidation until its batch finishes. A later
        // event must not accidentally label this still-running read as fresh.
        readingAll = all || previous == nil
        readingRooms = previous?.affected(by: requested) ?? []
        let id = readID, client = client
        readTask = Task { [weak self] in
            do {
                let value: HouseSnapshot
                if !all, let previous {
                    let rooms = previous.affected(by: requested)
                    if retry {
                        value = try await client.recoverHouse(previous, refreshing: rooms)
                    } else {
                        // The single read slot also covers recovery. Never
                        // poll failed members again as a healthy sibling plays.
                        value = try await client.refresh(previous, rooms: rooms.subtracting(previous.failures.keys))
                    }
                } else { value = try await client.houseSnapshot() }
                try Task.checkCancellation()
                await self?.readFinished(value, error: nil, id: id, generation: token)
            } catch {
                await self?.readFinished(nil, error: error.localizedDescription, id: id, generation: token)
            }
        }
    }

    private func readFinished(_ value: HouseSnapshot?, error: String?, id: UInt64, generation token: UInt64) {
        guard readID == id else { return }
        readTask = nil; readingAll = false; readingRooms.removeAll()
        guard active && generation == token else { scheduleRead(); return }
        if let value { snapshot = value }
        if let error { problem = error }
        else if value?.isComplete == false { problem = "Some rooms could not be refreshed; retrying." }
        else if connected { problem = nil }
        if error != nil {
            full = true; names.removeAll()
            armReadRetry()
        } else if value?.isComplete == false {
            // A healthy-room refresh retains unrelated failures; it neither
            // resets their deadline nor consumes another backoff interval.
            armReadRetry()
        } else {
            readDelay = timing.firstRetry
            cancelReadRetry()
        }
        if connected && problem == nil && !full && !retryPending && names.isEmpty {
            feedDelay = timing.firstRetry
            publish(.live)
        } else { publish(problem == nil ? .refreshing : .retrying) }
        scheduleRead()
    }

    private func cancelReadRetry() {
        retryID &+= 1
        readRetry?.cancel(); readRetry = nil; retryPending = false
    }

    private func armReadRetry() {
        guard readRetry == nil && !retryPending else { return }
        retryID &+= 1
        let delay = readDelay, token = generation, retry = retryID
        readDelay = min(timing.maxRetry, readDelay * 2)
        readRetry = Task { [weak self] in
            do {
                try await Task.sleep(for: delay)
                await self?.retryRead(generation: token, retry: retry)
            } catch { }
        }
    }

    private func retryRead(generation token: UInt64, retry: UInt64) {
        guard active && generation == token && retryID == retry else { return }
        readRetry = nil; retryPending = true
        scheduleRead()
    }

    private func openFeed() {
        guard active && feedTask == nil else { return }
        let token = generation, client = client, after = cursor
        feedTask = Task { [weak self] in
            do {
                let stream = try client.eventStream(after: after)
                for try await signal in stream {
                    try Task.checkCancellation()
                    await self?.receive(signal, generation: token)
                }
                try Task.checkCancellation()
                await self?.feedEnded("Live connection ended; reconnecting.", reset: false, generation: token)
            } catch {
                if !Task.isCancelled {
                    await self?.feedEnded(error.localizedDescription,
                                          reset: (error as? ClientError) == .eventOverflow, generation: token)
                }
            }
        }
    }

    private func receive(_ signal: EventSignal, generation token: UInt64) {
        guard active && generation == token else { return }
        switch signal {
        case .connected:
            connected = true; problem = nil
            // Mark cached rooms stale before any catalog publication can make
            // this new connection visible. Replay still requires a full read.
            invalidate()
            invalidateCatalogs()
            invalidatePanels()
        case .event(let event):
            if let id = event.id, UInt64(id) != nil { cursor = id }
            switch event.kind {
            case "events.reset":
                cursor = nil; invalidate(); invalidateCatalogs(); invalidatePanels()
            case "catalog.changed":
                let body = try? JSONDecoder().decode([String: JSONValue].self, from: Data(event.data.utf8))
                invalidateCatalogs(body)
            case "action.logged":
                if Self.invalidatesPanels(event.data) { invalidatePanels() }
            case "topology.changed", "player.health": invalidate()
            case "zone.state":
                let body = try? JSONDecoder().decode([String: JSONValue].self, from: Data(event.data.utf8))
                if let body, applyScalarDeltaIfEligible(body) {
                    return
                }
                if case .string(let room) = body?["room"] { invalidate(room) }
                else { invalidate() }
            case "dj.status":
                let body = try? JSONDecoder().decode([String: JSONValue].self, from: Data(event.data.utf8))
                if case .string(let room) = body?["zone"] { invalidate(room) }
                else { invalidate() }
            default: break
            }
        }
    }

    /// Read refusals are logged too: never turn a refused refresh into an
    /// event -> read -> refusal loop. Match the tool, not names in its detail.
    static func invalidatesPanels(_ data: String) -> Bool {
        struct Action: Decodable { let intent: String; let decision: String }
        guard let action = try? JSONDecoder().decode(Action.self, from: Data(data.utf8)),
              action.decision == "allow" || action.decision.hasPrefix("clamp:") else { return false }
        let tool = action.intent.split(separator: ":", maxSplits: 1, omittingEmptySubsequences: false)[0]
            .trimmingCharacters(in: .whitespacesAndNewlines)
        switch tool {
        case "save_scene", "delete_scene", "add_schedule", "remove_schedule",
             "pause_schedule", "resume_schedule", "set_sleep_timer", "undo", "undo_last",
             "add_to_queue", "remove_from_queue", "move_in_queue":
            return true
        default: return false
        }
    }

    private func feedEnded(_ error: String, reset: Bool, generation token: UInt64) {
        guard active && generation == token else { return }
        feedTask = nil; connected = false; problem = error
        if reset { cursor = nil }
        invalidate()
        let delay = feedDelay
        feedDelay = min(timing.maxRetry, feedDelay * 2)
        feedRetry = Task { [weak self] in
            do {
                try await Task.sleep(for: delay)
                await self?.reconnect(generation: token)
            } catch { }
        }
    }

    private func reconnect(generation token: UInt64) {
        guard active && generation == token else { return }
        feedRetry = nil; openFeed()
        // Read-only fallback remains useful even while SSE cannot connect.
        invalidate()
    }

    deinit {
        feedTask?.cancel(); readTask?.cancel(); flushTask?.cancel()
        feedRetry?.cancel(); readRetry?.cancel(); panelFlush?.cancel(); catalogFlush?.cancel(); output.finish()
    }
}
