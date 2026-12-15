import Foundation
#if canImport(FoundationNetworking)
import FoundationNetworking
#endif
import Testing
@testable import FrankenSonosKit

private actor GraceTestTransport: DaemonTransport {
    var zones: [Zone]
    var states: [RoomID: ZoneState]
    var streams: [AsyncThrowingStream<EventSignal, Error>.Continuation] = []

    init(zones: [Zone], states: [RoomID: ZoneState]) {
        self.zones = zones
        self.states = states
    }

    func setHouse(zones: [Zone], states: [RoomID: ZoneState]) {
        self.zones = zones
        self.states = states
    }

    func connectStream() {
        for continuation in streams {
            continuation.yield(.connected)
        }
    }

    func finishStreams() {
        for continuation in streams {
            continuation.finish()
        }
        streams.removeAll()
    }

    func send(_ request: URLRequest) async throws -> HTTPReply {
        let path = request.url?.path ?? ""
        let encoder = JSONEncoder()
        encoder.keyEncodingStrategy = .convertToSnakeCase
        if path == "/zones" {
            return HTTPReply(data: try encoder.encode(zones), status: 200)
        }
        if let zone = zones.first(where: { group in
            group.rooms.contains { path.hasPrefix("/zones/" + $0.address + "/") }
        }), let room = zone.rooms.first(where: { path.hasPrefix("/zones/" + $0.address + "/") }) {
            if path.hasSuffix("/state"), let state = states[room] {
                return HTTPReply(data: try encoder.encode(state), status: 200)
            }
            if path.hasSuffix("/queue") {
                let emptyQueue: [String: JSONValue] = [
                    "total": .integer(0),
                    "items": .array([]),
                    "revision": .string("1"),
                ]
                return HTTPReply(data: try JSONEncoder().encode(emptyQueue), status: 200)
            }
        }
        throw ClientError.unreadable
    }

    nonisolated func events(_ request: URLRequest) -> AsyncThrowingStream<EventSignal, Error> {
        AsyncThrowingStream { continuation in
            Task { await self.store(continuation) }
        }
    }

    private func store(_ continuation: AsyncThrowingStream<EventSignal, Error>.Continuation) {
        streams.append(continuation)
    }
}

private func makeFixtureZone(_ room: String = "Living", household: String = "S2") -> Zone {
    Zone(household: household, coordinatorRoom: room, members: [room], transportState: "playing")
}

private func makeFixtureState(_ zone: Zone, volume: Int = 25) -> ZoneState {
    let track = Track(uri: "fixture:track", title: "Track", creator: "Artist", album: "Album", durationSecs: 180, positionSecs: 15, queuePosition: 1)
    return ZoneState(zone: zone, transportState: "playing", volume: volume, mute: false, groupVolume: volume, track: track, shuffle: false, repeat: "off")
}

private func makeFixtureSnapshot(zones: [Zone]? = nil, failures: [RoomID: String] = [:]) -> HouseSnapshot {
    let resolvedZones = zones ?? [makeFixtureZone()]
    var states: [RoomID: ZoneState] = [:]
    for zone in resolvedZones {
        for room in zone.rooms where failures[room] == nil {
            states[room] = makeFixtureState(zone)
        }
    }
    return HouseSnapshot(zones: resolvedZones, states: states, failures: failures, observedAt: Date(timeIntervalSince1970: 1_700_000_000))
}

@Suite("Connection grace policy and snapshot cache")
struct ConnectionGraceTests {
    @Test func bannerAndStaleLabelsRespectGraceWindowAndFailureStates() {
        let snapshot = makeFixtureSnapshot()
        let connectingWithSnapshot = LiveHouseView(snapshot: snapshot, phase: .connecting, problem: nil, isConnected: false)
        let connectingEmpty = LiveHouseView(snapshot: nil, phase: .connecting, problem: nil, isConnected: false)
        let connectedLive = LiveHouseView(snapshot: snapshot, phase: .live, problem: nil, isConnected: true)
        let retrying = LiveHouseView(snapshot: snapshot, phase: .retrying, problem: "Live connection ended", isConnected: false)
        let problemView = LiveHouseView(snapshot: snapshot, phase: .connecting, problem: "Timed out", isConnected: false)
        let roomID = RoomID(household: "S2", room: "Living")
        let roomFailure = makeFixtureSnapshot(failures: [roomID: "Offline"])
        let partialView = LiveHouseView(snapshot: roomFailure, phase: .live, problem: nil, isConnected: true)

        #expect(ConnectionBannerPolicy.needsReconnectGrace(active: true, view: connectingWithSnapshot))
        #expect(ConnectionBannerPolicy.needsReconnectGrace(active: true, view: connectingEmpty))
        #expect(!ConnectionBannerPolicy.needsReconnectGrace(active: true, view: connectedLive))
        #expect(!ConnectionBannerPolicy.needsReconnectGrace(active: true, view: retrying))
        #expect(!ConnectionBannerPolicy.needsReconnectGrace(active: true, view: problemView))
        #expect(!ConnectionBannerPolicy.needsReconnectGrace(active: false, view: connectingWithSnapshot))

        // Silent connecting is suppressed during grace, shown after grace expires
        #expect(!ConnectionBannerPolicy.shouldShowBanner(active: true, view: connectingWithSnapshot, graceElapsed: false))
        #expect(ConnectionBannerPolicy.shouldShowBanner(active: true, view: connectingWithSnapshot, graceElapsed: true))
        #expect(!ConnectionBannerPolicy.shouldShowBanner(active: true, view: connectingEmpty, graceElapsed: false))
        #expect(ConnectionBannerPolicy.shouldShowBanner(active: true, view: connectingEmpty, graceElapsed: true))

        #expect(!ConnectionBannerPolicy.shouldShowStaleLabels(active: true, view: connectingWithSnapshot, graceElapsed: false))
        #expect(ConnectionBannerPolicy.shouldShowStaleLabels(active: true, view: connectingWithSnapshot, graceElapsed: true))

        // Immediate failures, retrying, room failures, and inactive state bypass grace
        #expect(ConnectionBannerPolicy.shouldShowBanner(active: false, view: connectedLive, graceElapsed: false))
        #expect(ConnectionBannerPolicy.shouldShowBanner(active: true, view: retrying, graceElapsed: false))
        #expect(ConnectionBannerPolicy.shouldShowBanner(active: true, view: problemView, graceElapsed: false))
        #expect(ConnectionBannerPolicy.shouldShowBanner(active: true, view: partialView, graceElapsed: false))
        #expect(ConnectionBannerPolicy.shouldShowStaleLabels(active: false, view: connectedLive, graceElapsed: false))
        #expect(ConnectionBannerPolicy.shouldShowStaleLabels(active: true, view: retrying, graceElapsed: false))
        #expect(ConnectionBannerPolicy.shouldShowStaleLabels(active: true, view: problemView, graceElapsed: false))

        // Connected live healthy snapshot hides banner & stale labels
        #expect(!ConnectionBannerPolicy.shouldShowBanner(active: true, view: connectedLive, graceElapsed: true))
        #expect(!ConnectionBannerPolicy.shouldShowStaleLabels(active: true, view: connectedLive, graceElapsed: true))
    }

    @Test func discoveryPromptWaitsDuringInitialConnectGrace() {
        let emptyConnecting = LiveHouseView(snapshot: nil, phase: .connecting, problem: nil, isConnected: false)
        let emptySnapshot = HouseSnapshot(zones: [], states: [:], failures: [:], observedAt: Date())
        let connectedEmpty = LiveHouseView(snapshot: emptySnapshot, phase: .live, problem: nil, isConnected: true)
        let errored = LiveHouseView(snapshot: nil, phase: .retrying, problem: "Refused", isConnected: false)

        #expect(!ConnectionBannerPolicy.shouldShowDiscoveryPrompt(
            active: true, view: emptyConnecting, selectedZone: nil,
            findingSpeakers: false, hasReportOrProblem: false, graceElapsed: false))
        #expect(ConnectionBannerPolicy.shouldShowDiscoveryPrompt(
            active: true, view: emptyConnecting, selectedZone: nil,
            findingSpeakers: false, hasReportOrProblem: false, graceElapsed: true))
        #expect(ConnectionBannerPolicy.shouldShowDiscoveryPrompt(
            active: true, view: connectedEmpty, selectedZone: nil,
            findingSpeakers: false, hasReportOrProblem: false, graceElapsed: false))
        #expect(ConnectionBannerPolicy.shouldShowDiscoveryPrompt(
            active: true, view: errored, selectedZone: nil,
            findingSpeakers: false, hasReportOrProblem: false, graceElapsed: false))
        #expect(ConnectionBannerPolicy.shouldShowDiscoveryPrompt(
            active: true, view: emptyConnecting, selectedZone: makeFixtureZone(),
            findingSpeakers: true, hasReportOrProblem: false, graceElapsed: false))
    }

    @Test func cachedHouseStateRoundTripsAndValidates() throws {
        let living = makeFixtureZone("Living")
        let room = RoomID(household: "S2", room: "Living")
        let snapshot = makeFixtureSnapshot(zones: [living])
        let cached = CachedHouseState(endpoint: "https://example.tailnet.ts.net", snapshot: snapshot, selectedRoom: room)

        let encoded = try JSONEncoder().encode(cached)
        let decoded = try JSONDecoder().decode(CachedHouseState.self, from: encoded)
        let validated = try decoded.validated()
        #expect(validated.endpoint == cached.endpoint)
        #expect(validated.selectedRoom == room)
        #expect(validated.snapshot.zones == [living])
        #expect(validated.snapshot.states[room]?.volume == 25)

        // Unknown room state fails validation
        let bogusRoom = RoomID(household: "S2", room: "Attic")
        let bogusZone = makeFixtureZone("Attic")
        let badSnapshot = HouseSnapshot(zones: [living], states: [bogusRoom: makeFixtureState(bogusZone)], failures: [:], observedAt: Date())
        let badCache = CachedHouseState(endpoint: cached.endpoint, snapshot: badSnapshot, selectedRoom: room)
        #expect(throws: ContractError.self) {
            _ = try badCache.validated()
        }

        // Group mismatch state fails validation
        let wrongGroupSnapshot = HouseSnapshot(zones: [living], states: [room: makeFixtureState(bogusZone)], failures: [:], observedAt: Date())
        let wrongGroupCache = CachedHouseState(endpoint: cached.endpoint, snapshot: wrongGroupSnapshot, selectedRoom: room)
        #expect(throws: ContractError.self) {
            _ = try wrongGroupCache.validated()
        }
    }

    @Test @MainActor func remoteModelRestoresCachedStateAndFallsBackIfCachedRoomVanished() async throws {
        let cachedZone = makeFixtureZone("Bedroom")
        let cachedRoom = RoomID(household: "S2", room: "Bedroom")
        let cachedSnapshot = makeFixtureSnapshot(zones: [cachedZone])

        let liveZone = makeFixtureZone("Kitchen")
        let liveRoom = RoomID(household: "S2", room: "Kitchen")
        let liveState = makeFixtureState(liveZone, volume: 40)
        let transport = GraceTestTransport(zones: [liveZone], states: [liveRoom: liveState])
        let client = DaemonClient(endpoint: try DaemonEndpoint("https://127.0.0.1:8099"), transport: transport)

        let model = RemoteModel(client: client, initialSnapshot: cachedSnapshot, initialRoom: cachedRoom)
        #expect(model.selectedZone == cachedZone)
        #expect(model.selectedState?.volume == 25)
        #expect(model.house?.isConnected == false)
        #expect(model.house?.freshRooms.isEmpty == true)

        var didConnect = false
        model.resume()
        for _ in 0..<40 {
            if !didConnect, await !transport.streams.isEmpty {
                await transport.connectStream()
                didConnect = true
            }
            if model.house?.isConnected == true && model.selectedZone == liveZone { break }
            try await Task.sleep(for: .milliseconds(25))
        }

        #expect(model.house?.isConnected == true)
        #expect(model.selectedZone == liveZone)
        #expect(model.selectedRoom == liveRoom)
        model.stop()
        await transport.finishStreams()
    }
}
