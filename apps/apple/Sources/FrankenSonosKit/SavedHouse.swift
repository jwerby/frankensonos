import Foundation

public struct SavedHouse: Identifiable, Codable, Equatable, Sendable {
    public let id: UUID
    public var name: String
    public var origin: String
    public var allowLocalHTTP: Bool
    public var isPrimary: Bool

    public init(
        id: UUID = UUID(),
        name: String,
        origin: String,
        allowLocalHTTP: Bool = false,
        isPrimary: Bool = false
    ) {
        self.id = id
        self.name = name
        self.origin = origin
        self.allowLocalHTTP = allowLocalHTTP
        self.isPrimary = isPrimary
    }

    public var displayHost: String {
        guard let components = URLComponents(string: origin), let host = components.host else {
            return origin
        }
        if let port = components.port {
            return "\(host):\(port)"
        }
        return host
    }
}

public struct SavedHouseStore: Codable, Equatable, Sendable {
    public var houses: [SavedHouse]
    public var activeHouseID: UUID?

    public init(houses: [SavedHouse] = [], activeHouseID: UUID? = nil) {
        self.houses = houses
        self.activeHouseID = activeHouseID
    }

    public var activeHouse: SavedHouse? {
        guard let activeHouseID else { return nil }
        return houses.first { $0.id == activeHouseID }
    }

    public static func load(json: String, legacyOrigin: String, legacyAllowLocalHTTP: Bool) -> SavedHouseStore {
        if let data = json.data(using: .utf8),
           var decoded = try? JSONDecoder().decode(SavedHouseStore.self, from: data),
           !decoded.houses.isEmpty {
            decoded.normalizeInvariants()
            return decoded
        }

        let trimmedLegacy = legacyOrigin.trimmingCharacters(in: .whitespacesAndNewlines)
        if !trimmedLegacy.isEmpty,
           let endpoint = try? DaemonEndpoint(trimmedLegacy, allowLocalHTTP: legacyAllowLocalHTTP) {
            let house = SavedHouse(
                name: "Home",
                origin: endpoint.url.absoluteString,
                allowLocalHTTP: legacyAllowLocalHTTP,
                isPrimary: true
            )
            return SavedHouseStore(houses: [house], activeHouseID: house.id)
        }

        return SavedHouseStore()
    }

    public func encodedJSON() -> String {
        guard let data = try? JSONEncoder().encode(self),
              let string = String(data: data, encoding: .utf8) else {
            return ""
        }
        return string
    }

    @discardableResult
    public mutating func upsert(
        name: String,
        origin: String,
        allowLocalHTTP: Bool = false,
        makePrimary: Bool? = nil,
        select: Bool = true
    ) throws -> SavedHouse {
        let trimmedName = name.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmedName.isEmpty else {
            throw ContractError.invalid("Enter a name for this house.")
        }
        let endpoint = try DaemonEndpoint(origin, allowLocalHTTP: allowLocalHTTP)
        let normalizedOrigin = endpoint.url.absoluteString

        if let index = houses.firstIndex(where: { $0.origin == normalizedOrigin }) {
            houses[index].name = trimmedName
            houses[index].allowLocalHTTP = allowLocalHTTP
            if let makePrimary {
                if makePrimary {
                    for i in houses.indices { houses[i].isPrimary = (i == index) }
                } else if houses.count > 1 {
                    houses[index].isPrimary = false
                    if !houses.contains(where: \.isPrimary),
                       let replacement = houses.indices.first(where: { $0 != index }) {
                        houses[replacement].isPrimary = true
                    }
                }
            }
            if select { activeHouseID = houses[index].id }
            normalizeInvariants()
            return houses[index]
        }

        let shouldBePrimary = makePrimary ?? houses.isEmpty
        if shouldBePrimary {
            for i in houses.indices { houses[i].isPrimary = false }
        }
        var created = SavedHouse(
            name: trimmedName,
            origin: normalizedOrigin,
            allowLocalHTTP: allowLocalHTTP,
            isPrimary: shouldBePrimary
        )
        if houses.isEmpty && !created.isPrimary {
            created.isPrimary = true
        }
        houses.append(created)
        if select { activeHouseID = created.id }
        normalizeInvariants()
        return houses.first { $0.id == created.id } ?? created
    }

    @discardableResult
    public mutating func select(id: UUID) -> SavedHouse? {
        guard let house = houses.first(where: { $0.id == id }) else {
            return nil
        }
        activeHouseID = id
        return house
    }

    public mutating func setPrimary(id: UUID) {
        guard houses.contains(where: { $0.id == id }) else { return }
        for i in houses.indices {
            houses[i].isPrimary = (houses[i].id == id)
        }
    }

    public mutating func remove(id: UUID) {
        houses.removeAll { $0.id == id }
        if activeHouseID == id {
            activeHouseID = nil
        }
        normalizeInvariants()
    }

    public static func cacheFilename(for endpoint: String) -> String {
        var hash: UInt64 = 14_695_981_039_346_656_037
        for byte in endpoint.utf8 {
            hash ^= UInt64(byte)
            hash &*= 1_099_511_628_211
        }
        let hex = String(hash, radix: 16, uppercase: false)
        let padded = String(repeating: "0", count: max(0, 16 - hex.count)) + hex
        return "frankensonos-house-cache-\(padded).json"
    }

    private mutating func normalizeInvariants() {
        if let activeHouseID, !houses.contains(where: { $0.id == activeHouseID }) {
            self.activeHouseID = nil
        }
        guard !houses.isEmpty else { return }
        var seenPrimary = false
        for i in houses.indices {
            if houses[i].isPrimary {
                if seenPrimary {
                    houses[i].isPrimary = false
                } else {
                    seenPrimary = true
                }
            }
        }
        if !seenPrimary {
            houses[0].isPrimary = true
        }
    }
}
