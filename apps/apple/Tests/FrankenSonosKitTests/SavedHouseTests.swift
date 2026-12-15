import Foundation
import Testing
@testable import FrankenSonosKit

@Suite("SavedHouseStore")
struct SavedHouseTests {
    @Test func legacyOriginMigrationCreatesPrimaryHome() {
        let store = SavedHouseStore.load(
            json: "",
            legacyOrigin: "https://EXAMPLE-A.TS.NET/",
            legacyAllowLocalHTTP: false
        )
        #expect(store.houses.count == 1)
        #expect(store.houses[0].name == "Home")
        #expect(store.houses[0].origin == "https://example-a.ts.net")
        #expect(store.houses[0].isPrimary)
        #expect(store.activeHouse?.id == store.houses[0].id)

        let invalid = SavedHouseStore.load(
            json: "",
            legacyOrigin: "http://example-a.ts.net",
            legacyAllowLocalHTTP: false
        )
        #expect(invalid.houses.isEmpty)
        #expect(invalid.activeHouse == nil)
    }

    @Test func upsertValidatesDeduplicatesAndRoundtrips() throws {
        var store = SavedHouseStore()
        let first = try store.upsert(name: "  Main House  ", origin: "https://HOUSE-A.TS.NET:8443/")
        #expect(first.name == "Main House")
        #expect(first.origin == "https://house-a.ts.net:8443")
        #expect(first.displayHost == "house-a.ts.net:8443")
        #expect(first.isPrimary)
        #expect(store.activeHouseID == first.id)

        let second = try store.upsert(name: "Cabin", origin: "https://house-b.ts.net")
        #expect(!second.isPrimary)
        #expect(second.displayHost == "house-b.ts.net")
        #expect(store.houses.count == 2)
        #expect(store.activeHouseID == second.id)

        #expect(throws: ContractError.self) {
            try store.upsert(name: "   ", origin: "https://house-c.ts.net")
        }
        #expect(throws: ContractError.self) {
            try store.upsert(name: "Remote HTTP", origin: "http://house-c.ts.net", allowLocalHTTP: false)
        }

        let updated = try store.upsert(name: "Mountain Cabin", origin: "https://HOUSE-B.TS.NET/")
        #expect(updated.id == second.id)
        #expect(store.houses.count == 2)
        #expect(store.activeHouse?.name == "Mountain Cabin")

        let encoded = store.encodedJSON()
        let reloaded = SavedHouseStore.load(json: encoded, legacyOrigin: "", legacyAllowLocalHTTP: false)
        #expect(reloaded == store)
    }

    @Test func selectSetPrimaryAndRemoveMaintainInvariants() throws {
        var store = SavedHouseStore()
        let first = try store.upsert(name: "Primary", origin: "https://house-a.ts.net")
        let second = try store.upsert(name: "Secondary", origin: "http://localhost:8099", allowLocalHTTP: true)

        #expect(store.select(id: first.id)?.id == first.id)
        #expect(store.select(id: UUID()) == nil)

        store.setPrimary(id: second.id)
        #expect(store.houses.first { $0.id == first.id }?.isPrimary == false)
        #expect(store.houses.first { $0.id == second.id }?.isPrimary == true)

        store.remove(id: second.id)
        #expect(store.houses.count == 1)
        #expect(store.houses[0].id == first.id)
        #expect(store.houses[0].isPrimary)
        #expect(store.activeHouseID == first.id)

        store.remove(id: first.id)
        #expect(store.houses.isEmpty)
        #expect(store.activeHouseID == nil)
    }

    @Test func cacheFilenameIsDeterministicAndUniquePerEndpoint() {
        let a1 = SavedHouseStore.cacheFilename(for: "https://house-a.ts.net")
        let a2 = SavedHouseStore.cacheFilename(for: "https://house-a.ts.net")
        let b = SavedHouseStore.cacheFilename(for: "https://house-b.ts.net")
        #expect(a1 == a2)
        #expect(a1 != b)
        #expect(a1.hasPrefix("frankensonos-house-cache-"))
        #expect(a1.hasSuffix(".json"))
    }
}
