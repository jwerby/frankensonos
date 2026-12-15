import Foundation
#if canImport(FoundationNetworking)
import FoundationNetworking
#endif
#if canImport(Network)
import Network
#endif
import Testing
@testable import FrankenSonosKit

private actor MockVolumeTransport: DaemonTransport {
    struct RecordedRequest: Sendable {
        let method: String
        let path: String
        let body: [String: JSONValue]
    }

    var requests: [RecordedRequest] = []
    var failNext = false
    var zonesReply: [Zone] = []
    private var holdNext = false
    private var held = false
    private var gate: CheckedContinuation<Void, Never>?

    func setZonesReply(_ zones: [Zone]) { zonesReply = zones }
    func holdFirstWrite() { holdNext = true }
    func setFailNext(_ value: Bool) { failNext = value }
    func isHeld() -> Bool { held }
    func releaseHold() {
        let saved = gate
        gate = nil
        held = false
        saved?.resume()
    }

    func send(_ request: URLRequest) async throws -> HTTPReply {
        let method = request.httpMethod ?? "GET"
        let path = request.url?.path.removingPercentEncoding ?? ""
        let body: [String: JSONValue]
        if let data = request.httpBody {
            body = (try? JSONDecoder().decode([String: JSONValue].self, from: data)) ?? [:]
        } else {
            body = [:]
        }
        requests.append(RecordedRequest(method: method, path: path, body: body))

        if holdNext {
            holdNext = false
            held = true
            await withCheckedContinuation { gate = $0 }
        }
        if failNext {
            failNext = false
            throw URLError(.timedOut)
        }
        if path == "/zones" {
            let encoder = JSONEncoder()
            encoder.keyEncodingStrategy = .convertToSnakeCase
            return HTTPReply(data: try encoder.encode(zonesReply), status: 200)
        }
        let replyObject: [String: JSONValue] = [
            "done": .string("Updated"),
            "changed": .bool(true),
            "volume": .integer(42)
        ]
        return HTTPReply(data: try JSONEncoder().encode(replyObject), status: 200)
    }

    nonisolated func events(_ request: URLRequest) -> AsyncThrowingStream<EventSignal, Error> {
        AsyncThrowingStream { $0.finish() }
    }
}

private actor DispatchRecorder {
    struct Call: Sendable, Equatable {
        let zoneID: RoomID
        let delta: Int
        let group: Bool
    }

    var calls: [Call] = []
    var results: [Int] = []
    var failFirst = false
    private var holdFirst = false
    private var enteredFirst = false
    private var gate: CheckedContinuation<Void, Never>?

    func setHoldFirst(_ value: Bool) { holdFirst = value }
    func setFailFirst(_ value: Bool) { failFirst = value }
    func hasEnteredFirst() -> Bool { enteredFirst }

    func releaseFirst() {
        let saved = gate
        gate = nil
        saved?.resume()
    }

    func record(zone: Zone, delta: Int, group: Bool) async throws -> CommandReceipt {
        calls.append(Call(zoneID: zone.id, delta: delta, group: group))
        if holdFirst {
            holdFirst = false
            enteredFirst = true
            await withCheckedContinuation { gate = $0 }
        }
        if failFirst {
            failFirst = false
            throw ClientError.http(503, "Busy")
        }
        return CommandReceipt(title: "Volume", detail: "Updated")
    }

    func recordResult(_ result: Result<CommandReceipt, Error>, delta: Int) {
        if case .success = result {
            results.append(delta)
        }
    }
}

private func makeZone(room: String = "Living", members: [String] = ["Living"]) -> Zone {
    Zone(household: "S2", coordinatorRoom: room, members: members, transportState: "playing")
}

@Suite("Hardware volume button detector and coalescer")
struct HardwareVolumeControlTests {
    @Test func detectorDetectsUpDownAndIgnoresAnchorReset() {
        var detector = VolumeButtonDetector(anchor: 0.5, initialVolume: 0.5)
        let t0 = Date(timeIntervalSince1970: 1_000)
        detector.arm(anchor: 0.5, currentVolume: 0.3, now: t0, suppressionDuration: 0.4)

        // Programmatic park to 0.5 inside suppression window is ignored.
        #expect(detector.handleOutputVolume(0.5, at: t0.addingTimeInterval(0.05)) == nil)

        // Sub-deadband jitter is ignored.
        #expect(detector.handleOutputVolume(0.502, at: t0.addingTimeInterval(0.5)) == nil)

        // Volume Up click.
        let up = detector.handleOutputVolume(0.5625, at: t0.addingTimeInterval(0.6))
        #expect(up?.direction == .up)
        #expect(up?.needsReset == true)

        // Reset back to 0.5 inside new suppression window is ignored.
        detector.beginResetSuppression(until: t0.addingTimeInterval(1.0))
        #expect(detector.handleOutputVolume(0.5, at: t0.addingTimeInterval(0.7)) == nil)

        // Volume Down click.
        let down = detector.handleOutputVolume(0.4375, at: t0.addingTimeInterval(1.1))
        #expect(down?.direction == .down)
        #expect(down?.needsReset == true)
    }

    @Test func detectorFallsBackToRelativeModeWhenResetIsIgnored() {
        var detector = VolumeButtonDetector(anchor: 0.5, initialVolume: 0.5)
        let t0 = Date(timeIntervalSince1970: 2_000)
        detector.arm(anchor: 0.5, currentVolume: 0.5, now: t0, suppressionDuration: 0.1)

        // First click moves to 0.5625, reset fails and stays at 0.5625.
        let first = detector.handleOutputVolume(0.5625, at: t0.addingTimeInterval(0.2))
        #expect(first?.direction == .up)
        detector.verifyReset(currentVolume: 0.5625)
        #expect(detector.fallbackRelativeMode == true)

        // Next click down to 0.500 (or up to 0.625) compares against lastObserved 0.5625.
        let second = detector.handleOutputVolume(0.625, at: t0.addingTimeInterval(0.4))
        #expect(second?.direction == .up)

        let third = detector.handleOutputVolume(0.5625, at: t0.addingTimeInterval(0.6))
        #expect(third?.direction == .down)

        // When a later reset to 0.5 succeeds, detector exits fallback mode.
        detector.verifyReset(currentVolume: 0.5)
        #expect(detector.fallbackRelativeMode == false)
    }

    @Test func coalescerDispatchesImmediatelyThenBatchesInFlightClicks() async throws {
        let recorder = DispatchRecorder()
        await recorder.setHoldFirst(true)
        let coalescer = VolumeDeltaCoalescer(
            dispatch: { zone, delta, group in
                try await recorder.record(zone: zone, delta: delta, group: group)
            },
            onResult: { result, _, delta in
                await recorder.recordResult(result, delta: delta)
            }
        )

        let living = makeZone(room: "Living", members: ["Living", "Kitchen"])
        await coalescer.enqueue(delta: 3, zone: living, group: true)

        let deadline = ContinuousClock.now.advanced(by: .seconds(2))
        while !(await recorder.hasEnteredFirst()) {
            guard ContinuousClock.now < deadline else {
                Issue.record("Timed out waiting for first coalescer dispatch")
                return
            }
            try await Task.sleep(for: .milliseconds(5))
        }

        // Queue three rapid clicks while first dispatch is in flight.
        await coalescer.enqueue(delta: 3, zone: living, group: true)
        await coalescer.enqueue(delta: 3, zone: living, group: true)
        await coalescer.enqueue(delta: 3, zone: living, group: true)

        await recorder.releaseFirst()

        let flushDeadline = ContinuousClock.now.advanced(by: .seconds(2))
        while (await recorder.calls.count) < 2 {
            guard ContinuousClock.now < flushDeadline else {
                Issue.record("Timed out waiting for second coalesced dispatch")
                return
            }
            try await Task.sleep(for: .milliseconds(5))
        }

        let calls = await recorder.calls
        #expect(calls == [
            DispatchRecorder.Call(zoneID: living.id, delta: 3, group: true),
            DispatchRecorder.Call(zoneID: living.id, delta: 9, group: true)
        ])
    }

    @Test func coalescerSwitchesTargetZoneAndRecoversFromErrors() async throws {
        let recorder = DispatchRecorder()
        await recorder.setHoldFirst(true)
        await recorder.setFailFirst(true)
        let coalescer = VolumeDeltaCoalescer(
            dispatch: { zone, delta, group in
                try await recorder.record(zone: zone, delta: delta, group: group)
            },
            onResult: { result, _, delta in
                await recorder.recordResult(result, delta: delta)
            }
        )

        let living = makeZone(room: "Living")
        let garage = makeZone(room: "Garage")

        await coalescer.enqueue(delta: 3, zone: living, group: false)
        let deadline = ContinuousClock.now.advanced(by: .seconds(2))
        while !(await recorder.hasEnteredFirst()) {
            guard ContinuousClock.now < deadline else {
                Issue.record("Timed out waiting for first dispatch")
                return
            }
            try await Task.sleep(for: .milliseconds(5))
        }

        await coalescer.enqueue(delta: 3, zone: living, group: false)
        await coalescer.enqueue(delta: -5, zone: garage, group: false)
        await recorder.releaseFirst()

        let flushDeadline = ContinuousClock.now.advanced(by: .seconds(2))
        while (await recorder.calls.count) < 2 {
            guard ContinuousClock.now < flushDeadline else {
                Issue.record("Timed out waiting for second dispatch after error")
                return
            }
            try await Task.sleep(for: .milliseconds(5))
        }

        let calls = await recorder.calls
        #expect(calls == [
            DispatchRecorder.Call(zoneID: living.id, delta: 3, group: false),
            DispatchRecorder.Call(zoneID: garage.id, delta: -5, group: false)
        ])
    }

    @Test func daemonClientFastPathEncodesVolumeAndTransport() async throws {
        let transport = MockVolumeTransport()
        let client = DaemonClient(
            endpoint: try DaemonEndpoint("https://pihole2-1.tail96d2b.ts.net"),
            transport: transport
        )

        let grouped = makeZone(room: "Living", members: ["Living", "Kitchen"])
        let single = makeZone(room: "Garage", members: ["Garage"])

        _ = try await client.adjustVolume(delta: 3, in: grouped, group: true)
        _ = try await client.adjustVolume(delta: -3, in: single, group: true)
        _ = try await client.sendImmediateTransport(.togglePlayPause, in: single, isCurrentlyPlaying: true)
        _ = try await client.sendImmediateTransport(.togglePlayPause, in: single, isCurrentlyPlaying: false)

        let requests = await transport.requests
        #expect(requests.count == 4)

        #expect(requests[0].method == "POST")
        #expect(requests[0].path == "/volume")
        #expect(requests[0].body["zone"] == .string("Living@S2"))
        #expect(requests[0].body["delta"] == .integer(3))
        #expect(requests[0].body["group"] == .bool(true))

        #expect(requests[1].path == "/volume")
        #expect(requests[1].body["zone"] == .string("Garage@S2"))
        #expect(requests[1].body["delta"] == .integer(-3))
        #expect(requests[1].body["group"] == nil)

        #expect(requests[2].path == "/pause")
        #expect(requests[2].body["zone"] == .string("Garage@S2"))

        #expect(requests[3].path == "/resume")
        #expect(requests[3].body["zone"] == .string("Garage@S2"))
    }

    @Test func daemonClientSingleRoomSeekGroupUngroupAndPauseAll() async throws {
        let transport = MockVolumeTransport()
        let grouped = makeZone(room: "Living", members: ["Living", "Kitchen"])
        let single = makeZone(room: "Garage", members: ["Garage"])
        await transport.setZonesReply([grouped, single])

        let client = DaemonClient(
            endpoint: try DaemonEndpoint("https://example-a.ts.net"),
            transport: transport
        )

        _ = try await client.adjustVolume(delta: 4, in: grouped, room: "Kitchen", group: false)
        _ = try await client.seek(95, in: grouped)
        _ = try await client.joinRoom("Garage", from: single, to: grouped)
        _ = try await client.ungroupRoom("Kitchen", in: grouped)
        _ = try await client.pauseEverywhere()

        let writes = await transport.requests.filter { $0.method == "POST" }
        #expect(writes.count == 5)

        #expect(writes[0].path == "/volume")
        #expect(writes[0].body["zone"] == .string("Kitchen@S2"))
        #expect(writes[0].body["delta"] == .integer(4))
        #expect(writes[0].body["group"] == nil)

        #expect(writes[1].path == "/seek")
        #expect(writes[1].body["zone"] == .string("Living@S2"))
        #expect(writes[1].body["to_secs"] == .integer(95))

        #expect(writes[2].path == "/group")
        #expect(writes[2].body["zone"] == .string("Garage@S2"))
        #expect(writes[2].body["to"] == .string("Living@S2"))

        #expect(writes[3].path == "/ungroup")
        #expect(writes[3].body["zone"] == .string("Kitchen@S2"))

        #expect(writes[4].path == "/pause")
        #expect(writes[4].body["zone"] == .string("everywhere"))
    }

    #if canImport(Network)
    @Test func urlSessionTransportBuffersChunksAndRejectsOversize() async throws {
        final class ServerBox: @unchecked Sendable {
            let lock = NSLock()
            var responseChunks: [Data] = []
            func nextChunks() -> [Data] {
                lock.withLock { responseChunks }
            }
            func setChunks(_ chunks: [Data]) {
                lock.withLock { responseChunks = chunks }
            }
        }
        let box = ServerBox()
        let params = NWParameters.tcp
        let listener = try NWListener(using: params, on: .any)
        let queue = DispatchQueue(label: "test.loopback.http")
        let port: UInt16 = try await withCheckedThrowingContinuation { cont in
            listener.stateUpdateHandler = { state in
                switch state {
                case .ready:
                    if let assigned = listener.port?.rawValue {
                        cont.resume(returning: assigned)
                    }
                case .failed(let error):
                    cont.resume(throwing: error)
                default:
                    break
                }
            }
            listener.newConnectionHandler = { conn in
                conn.start(queue: queue)
                conn.receive(minimumIncompleteLength: 1, maximumLength: 8_192) { _, _, _, _ in
                    let chunks = box.nextChunks()
                    @Sendable func sendNext(_ idx: Int) {
                        guard idx < chunks.count else {
                            conn.send(content: nil, contentContext: .finalMessage, isComplete: true, completion: .contentProcessed { _ in
                                conn.cancel()
                            })
                            return
                        }
                        conn.send(content: chunks[idx], completion: .contentProcessed { _ in
                            sendNext(idx + 1)
                        })
                    }
                    sendNext(0)
                }
            }
            listener.start(queue: queue)
        }
        defer { listener.cancel() }

        let transport = URLSessionTransport()
        let endpoint = try DaemonEndpoint("http://127.0.0.1:\(port)", allowLocalHTTP: true)

        let bodyA = Data("{\"status\":".utf8)
        let bodyB = Data("\"ok\"}".utf8)
        let head = Data("HTTP/1.1 200 OK\r\nContent-Type: application/json\r\nContent-Length: \(bodyA.count + bodyB.count)\r\nConnection: close\r\n\r\n".utf8)
        box.setChunks([head + bodyA, bodyB])

        var req = URLRequest(url: try endpoint.resource(["health"]))
        req.httpMethod = "GET"
        let reply = try await transport.send(req)
        #expect(reply.status == 200)
        #expect(String(data: reply.data, encoding: .utf8) == "{\"status\":\"ok\"}")

        let hugeHead = Data("HTTP/1.1 200 OK\r\nContent-Length: \(URLSessionTransport.maxReplyBytes + 128)\r\nConnection: close\r\n\r\n".utf8)
        box.setChunks([hugeHead])
        var badReq = URLRequest(url: try endpoint.resource(["zones"]))
        badReq.httpMethod = "GET"
        await #expect(throws: Error.self) {
            _ = try await transport.send(badReq)
        }
    }
    #endif

    @Test func detectorHandlesUnparkedBoundariesAndRapidOpposingClicks() {
        var detector = VolumeButtonDetector(anchor: 0.5, initialVolume: 0.0)
        let t0 = Date(timeIntervalSince1970: 3_000)

        // Unparked at 0.0: pressing Volume Up to 0.0625 must classify as .up, not .down.
        detector.arm(anchor: 0.5, currentVolume: 0.0, now: t0, suppressionDuration: 0.1)
        let fromZero = detector.handleOutputVolume(0.0625, at: t0.addingTimeInterval(0.02))
        #expect(fromZero?.direction == .up)

        // Unparked at 1.0: pressing Volume Down to 0.9375 must classify as .down, not .up.
        detector.arm(anchor: 0.5, currentVolume: 1.0, now: t0.addingTimeInterval(1.0), suppressionDuration: 0.1)
        let fromMax = detector.handleOutputVolume(0.9375, at: t0.addingTimeInterval(1.02))
        #expect(fromMax?.direction == .down)

        // Parked at 0.5: rapid Up -> Up -> Down inside 60ms before reset completes.
        detector.arm(anchor: 0.5, currentVolume: 0.5, now: t0.addingTimeInterval(2.0), suppressionDuration: 0.1)
        let click1 = detector.handleOutputVolume(0.5625, at: t0.addingTimeInterval(2.2))
        let click2 = detector.handleOutputVolume(0.625, at: t0.addingTimeInterval(2.22))
        let click3 = detector.handleOutputVolume(0.5625, at: t0.addingTimeInterval(2.24))
        #expect(click1?.direction == .up)
        #expect(click2?.direction == .up)
        #expect(click3?.direction == .down)
    }

    @Test func coalescerClampsAccumulatedDeltaToMaxStepPerFlush() async throws {
        let recorder = DispatchRecorder()
        await recorder.setHoldFirst(true)
        let coalescer = VolumeDeltaCoalescer(
            maxStepPerFlush: 15,
            dispatch: { zone, delta, group in
                try await recorder.record(zone: zone, delta: delta, group: group)
            }
        )

        let living = makeZone(room: "Living")
        await coalescer.enqueue(delta: 3, zone: living, group: false)

        let deadline = ContinuousClock.now.advanced(by: .seconds(2))
        while !(await recorder.hasEnteredFirst()) {
            guard ContinuousClock.now < deadline else {
                Issue.record("Timed out waiting for first dispatch")
                return
            }
            try await Task.sleep(for: .milliseconds(5))
        }

        // Queue +25 while first dispatch is in flight; should clamp to +15.
        for _ in 0..<5 {
            await coalescer.enqueue(delta: 5, zone: living, group: false)
        }
        await recorder.releaseFirst()

        let flushDeadline = ContinuousClock.now.advanced(by: .seconds(2))
        while (await recorder.calls.count) < 2 {
            guard ContinuousClock.now < flushDeadline else {
                Issue.record("Timed out waiting for clamped dispatch")
                return
            }
            try await Task.sleep(for: .milliseconds(5))
        }

        let calls = await recorder.calls
        #expect(calls.count == 2)
        #expect(calls[1].delta == 15)
    }

    @Test func liveHouseAppliesScalarVolumeDeltaWithoutDroppingFreshness() async throws {
        actor ScalarTransport: DaemonTransport {
            let zone = Zone(household: "S2", coordinatorRoom: "Living", members: ["Living"], transportState: "playing")
            var stateReadCount = 0
            var streamContinuation: AsyncThrowingStream<EventSignal, Error>.Continuation?

            func send(_ request: URLRequest) async throws -> HTTPReply {
                let path = request.url?.path ?? ""
                let encoder = JSONEncoder()
                encoder.keyEncodingStrategy = .convertToSnakeCase
                if path == "/zones" {
                    return HTTPReply(data: try encoder.encode([zone]), status: 200)
                }
                stateReadCount += 1
                let state = ZoneState(zone: zone, transportState: "playing", volume: 20, mute: false,
                                      groupVolume: 20, track: nil, shuffle: false, repeat: "off")
                return HTTPReply(data: try encoder.encode(state), status: 200)
            }

            nonisolated func events(_ request: URLRequest) -> AsyncThrowingStream<EventSignal, Error> {
                let pair = AsyncThrowingStream<EventSignal, Error>.makeStream()
                Task { await store(pair.continuation) }
                return pair.stream
            }

            private func store(_ continuation: AsyncThrowingStream<EventSignal, Error>.Continuation) {
                streamContinuation = continuation
                continuation.yield(.connected)
            }

            func emitVolume(_ volume: Int) {
                streamContinuation?.yield(.event(ServerEvent(
                    id: "42",
                    kind: "zone.state",
                    data: "{\"room\":\"Living\",\"volume\":\(volume)}"
                )))
            }
        }

        let transport = ScalarTransport()
        let client = DaemonClient(endpoint: try DaemonEndpoint("https://pihole2-1.tail96d2b.ts.net"), transport: transport)
        let live = LiveHouse(client: client)

        let collector = Task<[LiveHouseView], Never> {
            var collected: [LiveHouseView] = []
            for await view in live.updates {
                collected.append(view)
                if let latest = collected.last,
                   latest.isFresh,
                   latest.snapshot?.states[RoomID(household: "S2", room: "Living")]?.volume == 25 {
                    break
                }
            }
            return collected
        }

        await live.resume()

        let readyDeadline = ContinuousClock.now.advanced(by: .seconds(3))
        while (await transport.stateReadCount) < 1 {
            guard ContinuousClock.now < readyDeadline else {
                Issue.record("Timed out waiting for initial LiveHouse read")
                await live.stop()
                return
            }
            try await Task.sleep(for: .milliseconds(10))
        }
        // Wait briefly for initial .live view to settle before emitting SSE volume delta.
        try await Task.sleep(for: .milliseconds(100))
        await transport.emitVolume(25)

        let views = await collector.value
        try await Task.sleep(for: .milliseconds(350))
        let finalReadCount = await transport.stateReadCount
        await live.stop()

        let updated = views.last
        #expect(updated?.phase == .live)
        #expect(updated?.isFresh == true)
        #expect(updated?.snapshot?.states[RoomID(household: "S2", room: "Living")]?.volume == 25)
        // Only the 1 initial read should have occurred; scalar delta must not trigger an extra GET /state.
        #expect(finalReadCount == 1)
    }
}
