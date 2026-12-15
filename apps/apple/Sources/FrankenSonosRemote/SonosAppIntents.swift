#if os(iOS)
import AppIntents
import Foundation
import FrankenSonosKit

private enum SonosIntentError: Error, LocalizedError {
    case noHouseConfigured
    case noRoomsAvailable
    case houseNotFound(String)

    var errorDescription: String? {
        switch self {
        case .noHouseConfigured:
            "Open FrankenSonos first and connect to a house."
        case .noRoomsAvailable:
            "No Sonos rooms are currently available in this house."
        case .houseNotFound(let name):
            "No saved house matched \"\(name)\"."
        }
    }
}

private enum SonosIntentRunner {
    static func activeStore() -> SavedHouseStore {
        let defaults = UserDefaults.standard
        return SavedHouseStore.load(
            json: defaults.string(forKey: "frankensonos.savedHouses") ?? "",
            legacyOrigin: defaults.string(forKey: "frankensonos.daemonOrigin") ?? "",
            legacyAllowLocalHTTP: defaults.bool(forKey: "frankensonos.localHTTP")
        )
    }

    static func activeEndpoint() throws -> (house: SavedHouse?, client: DaemonClient) {
        let defaults = UserDefaults.standard
        let store = activeStore()
        if let house = store.activeHouse ?? store.houses.first {
            let endpoint = try DaemonEndpoint(house.origin, allowLocalHTTP: house.allowLocalHTTP)
            return (house, DaemonClient(endpoint: endpoint))
        }
        let legacyOrigin = defaults.string(forKey: "frankensonos.daemonOrigin") ?? ""
        let allowHTTP = defaults.bool(forKey: "frankensonos.localHTTP")
        guard !legacyOrigin.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty else {
            throw SonosIntentError.noHouseConfigured
        }
        let endpoint = try DaemonEndpoint(legacyOrigin, allowLocalHTTP: allowHTTP)
        return (nil, DaemonClient(endpoint: endpoint))
    }

    static func resolveZone(client: DaemonClient, roomName: String?) async throws -> (zone: Zone, room: String?) {
        let zones = try await client.zones()
        guard !zones.isEmpty else {
            throw SonosIntentError.noRoomsAvailable
        }
        let requested = roomName?.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
        if !requested.isEmpty {
            if let exactMember = zones.first(where: { z in
                z.members.contains { $0.localizedCaseInsensitiveCompare(requested) == .orderedSame }
            }) {
                let matched = exactMember.members.first { $0.localizedCaseInsensitiveCompare(requested) == .orderedSame }
                return (exactMember, matched)
            }
            if let partial = zones.first(where: { z in
                z.members.contains { $0.localizedCaseInsensitiveContains(requested) } ||
                z.title.localizedCaseInsensitiveContains(requested)
            }) {
                let matched = partial.members.first { $0.localizedCaseInsensitiveContains(requested) }
                return (partial, matched)
            }
        }
        if let savedAddress = UserDefaults.standard.string(forKey: "frankensonos.activeRoom") {
            let parts = savedAddress.split(separator: "@", maxSplits: 1).map(String.init)
            if parts.count == 2 {
                let savedRoom = parts[0]
                let savedHousehold = parts[1]
                if let matchedZone = zones.first(where: {
                    $0.household == savedHousehold && $0.members.contains(savedRoom)
                }) {
                    return (matchedZone, savedRoom)
                }
            }
        }
        return (zones[0], zones[0].coordinatorRoom)
    }

    static func savedStepSize() -> Int {
        let stored = UserDefaults.standard.integer(forKey: "frankensonos.hardwareVolume.stepSize")
        return (1...10).contains(stored) ? stored : 5
    }

    static func targetSingleRoom() -> Bool {
        UserDefaults.standard.bool(forKey: "frankensonos.hardwareVolume.targetSingleRoom")
    }
}

struct PlayPauseSonosIntent: AppIntent {
    static let title: LocalizedStringResource = "Play or Pause Sonos"
    static let description = IntentDescription("Toggles playback on your active or named Sonos room.")
    static let openAppWhenRun = false

    @Parameter(title: "Room")
    var roomName: String?

    func perform() async throws -> some IntentResult & ProvidesDialog {
        let (_, client) = try SonosIntentRunner.activeEndpoint()
        let (zone, _) = try await SonosIntentRunner.resolveZone(client: client, roomName: roomName)
        let state = try await client.state(zone)
        _ = try await client.sendImmediateTransport(
            .togglePlayPause,
            in: zone,
            isCurrentlyPlaying: state.isPlaying
        )
        return .result(dialog: "\(state.isPlaying ? "Paused" : "Playing") \(zone.title).")
    }
}

struct VolumeUpSonosIntent: AppIntent {
    static let title: LocalizedStringResource = "Turn Up Sonos Volume"
    static let description = IntentDescription("Raises Sonos volume using your configured step size.")
    static let openAppWhenRun = false

    func perform() async throws -> some IntentResult & ProvidesDialog {
        let (_, client) = try SonosIntentRunner.activeEndpoint()
        let (zone, room) = try await SonosIntentRunner.resolveZone(client: client, roomName: nil)
        let step = SonosIntentRunner.savedStepSize()
        let singleRoom = SonosIntentRunner.targetSingleRoom() && zone.members.count > 1
        let receipt = try await client.adjustVolume(
            delta: step,
            in: zone,
            room: singleRoom ? (room ?? zone.coordinatorRoom) : nil,
            group: !singleRoom && zone.members.count > 1
        )
        return .result(dialog: IntentDialog("\(receipt.detail)"))
    }
}

struct VolumeDownSonosIntent: AppIntent {
    static let title: LocalizedStringResource = "Turn Down Sonos Volume"
    static let description = IntentDescription("Lowers Sonos volume using your configured step size.")
    static let openAppWhenRun = false

    func perform() async throws -> some IntentResult & ProvidesDialog {
        let (_, client) = try SonosIntentRunner.activeEndpoint()
        let (zone, room) = try await SonosIntentRunner.resolveZone(client: client, roomName: nil)
        let step = SonosIntentRunner.savedStepSize()
        let singleRoom = SonosIntentRunner.targetSingleRoom() && zone.members.count > 1
        let receipt = try await client.adjustVolume(
            delta: -step,
            in: zone,
            room: singleRoom ? (room ?? zone.coordinatorRoom) : nil,
            group: !singleRoom && zone.members.count > 1
        )
        return .result(dialog: IntentDialog("\(receipt.detail)"))
    }
}

struct AdjustSonosVolumeIntent: AppIntent {
    static let title: LocalizedStringResource = "Adjust Sonos Volume"
    static let description = IntentDescription("Changes Sonos volume by a specific step on a room or group.")
    static let openAppWhenRun = false

    @Parameter(title: "Change", default: 5)
    var delta: Int

    @Parameter(title: "Room")
    var roomName: String?

    @Parameter(title: "Whole Group", default: true)
    var wholeGroup: Bool

    func perform() async throws -> some IntentResult & ProvidesDialog {
        let (_, client) = try SonosIntentRunner.activeEndpoint()
        let (zone, room) = try await SonosIntentRunner.resolveZone(client: client, roomName: roomName)
        let singleRoom = !wholeGroup && zone.members.count > 1
        let receipt = try await client.adjustVolume(
            delta: delta,
            in: zone,
            room: singleRoom ? (room ?? zone.coordinatorRoom) : nil,
            group: wholeGroup && zone.members.count > 1
        )
        return .result(dialog: IntentDialog("\(receipt.detail)"))
    }
}

struct PauseAllSonosIntent: AppIntent {
    static let title: LocalizedStringResource = "Pause All Sonos"
    static let description = IntentDescription("Pauses playback across every room in the active house.")
    static let openAppWhenRun = false

    func perform() async throws -> some IntentResult & ProvidesDialog {
        let (house, client) = try SonosIntentRunner.activeEndpoint()
        _ = try await client.pauseEverywhere()
        let houseLabel = house?.name ?? "your house"
        return .result(dialog: "Paused all rooms in \(houseLabel).")
    }
}

struct SwitchSonosHouseIntent: AppIntent {
    static let title: LocalizedStringResource = "Switch Sonos House"
    static let description = IntentDescription("Selects a saved FrankenSonos house as the active house.")
    static let openAppWhenRun = false

    @Parameter(title: "House")
    var houseName: String

    func perform() async throws -> some IntentResult & ProvidesDialog {
        var store = SonosIntentRunner.activeStore()
        let trimmed = houseName.trimmingCharacters(in: .whitespacesAndNewlines)
        guard let target = store.houses.first(where: {
            $0.name.localizedCaseInsensitiveCompare(trimmed) == .orderedSame
        }) ?? store.houses.first(where: {
            !trimmed.isEmpty && $0.name.localizedCaseInsensitiveContains(trimmed)
        }) else {
            throw SonosIntentError.houseNotFound(houseName)
        }
        store.select(id: target.id)
        let defaults = UserDefaults.standard
        defaults.set(store.encodedJSON(), forKey: "frankensonos.savedHouses")
        defaults.set(target.origin, forKey: "frankensonos.daemonOrigin")
        defaults.set(target.allowLocalHTTP, forKey: "frankensonos.localHTTP")
        return .result(dialog: "Switched active house to \(target.name).")
    }
}

struct FrankenSonosShortcuts: AppShortcutsProvider {
    static var appShortcuts: [AppShortcut] {
        AppShortcut(
            intent: PlayPauseSonosIntent(),
            phrases: [
                "Play or pause \(.applicationName)",
                "Toggle \(.applicationName) playback"
            ],
            shortTitle: "Play / Pause Sonos",
            systemImageName: "playpause.fill"
        )
        AppShortcut(
            intent: VolumeUpSonosIntent(),
            phrases: [
                "Turn up \(.applicationName)",
                "Volume up on \(.applicationName)"
            ],
            shortTitle: "Sonos Volume Up",
            systemImageName: "speaker.plus.fill"
        )
        AppShortcut(
            intent: VolumeDownSonosIntent(),
            phrases: [
                "Turn down \(.applicationName)",
                "Volume down on \(.applicationName)"
            ],
            shortTitle: "Sonos Volume Down",
            systemImageName: "speaker.minus.fill"
        )
        AppShortcut(
            intent: PauseAllSonosIntent(),
            phrases: [
                "Pause everything in \(.applicationName)",
                "Stop all music in \(.applicationName)"
            ],
            shortTitle: "Pause All Sonos",
            systemImageName: "pause.circle.fill"
        )
    }
}
#endif
