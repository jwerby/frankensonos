import Foundation
#if canImport(FoundationNetworking)
import FoundationNetworking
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
    private var holdNext = false
    private var held = false
    private var gate: CheckedContinuation<Void, Never>?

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
}
