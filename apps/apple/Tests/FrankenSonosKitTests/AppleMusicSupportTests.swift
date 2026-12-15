import Foundation
import Testing
@testable import FrankenSonosKit

@Suite("Apple Music MusicKit URI and command support")
struct AppleMusicSupportTests {
    @Test func uriBuilderPrefersCatalogIDAndFallsBackToLibraryTrack() {
        #expect(
            AppleMusicURIBuilder.songURI(catalogID: "1440857781", libraryID: "i.FixtureLib01")
                == "applemusic:track:1440857781"
        )
        #expect(
            AppleMusicURIBuilder.songURI(catalogID: nil, libraryID: "i.FixtureLib01")
                == "applemusic:librarytrack:i.FixtureLib01"
        )
        #expect(
            AppleMusicURIBuilder.songURI(catalogID: "i.LocalOnly", libraryID: "i.LocalOnly")
                == "applemusic:librarytrack:i.LocalOnly"
        )
        #expect(AppleMusicURIBuilder.songURI(catalogID: "bad/id", libraryID: "also/bad") == nil)
        #expect(AppleMusicURIBuilder.albumURI(catalogID: "99887766") == "applemusic:album:99887766")
        #expect(AppleMusicURIBuilder.albumURI(catalogID: "l.LocalOnlyAlbum") == nil)
        #expect(AppleMusicURIBuilder.playlistURI(globalID: "pl.u-Fixture01") == "applemusic:playlist:pl.u-Fixture01")
        #expect(AppleMusicURIBuilder.playlistURI(globalID: "p.LocalOnlyPlaylist") == nil)
    }

    @Test func playParametersJSONExtractsExpectedIDs() throws {
        let json = Data(#"{"catalogId":"1440857781","id":"i.Local01"}"#.utf8)
        #expect(AppleMusicURIBuilder.extractPlayParameterID(from: json, keys: ["catalogId", "id"]) == "1440857781")

        let numericJSON = Data(#"{"catalogId":1440857781}"#.utf8)
        #expect(AppleMusicURIBuilder.extractPlayParameterID(from: numericJSON, keys: ["catalogId", "id"]) == "1440857781")

        let badJSON = Data(#"{"catalogId":"bad/id","globalId":"pl.u-Fixture01"}"#.utf8)
        #expect(AppleMusicURIBuilder.extractPlayParameterID(from: badJSON, keys: ["catalogId", "globalId"]) == "pl.u-Fixture01")
    }

    @Test func preferredMusicServiceFlags() {
        #expect(PreferredMusicService.both.includesAppleMusic)
        #expect(PreferredMusicService.both.includesSpotify)
        #expect(PreferredMusicService.appleMusic.includesAppleMusic)
        #expect(!PreferredMusicService.appleMusic.includesSpotify)
        #expect(!PreferredMusicService.spotify.includesAppleMusic)
        #expect(PreferredMusicService.spotify.includesSpotify)
    }

    @Test func nativeCommandEncodesOptionalTitleForPlayAndQueue() throws {
        let zone = Zone(household: "S2", coordinatorRoom: "Living", members: ["Living"], transportState: "playing")

        let playPayload = try NativeCommand.playSource("applemusic:track:1440857781", title: "Sample Song").payload(in: zone)
        #expect(playPayload.path == ["play"])
        #expect(playPayload.body["source_uri"] == .string("applemusic:track:1440857781"))
        #expect(playPayload.body["title"] == .string("Sample Song"))

        let queuePayload = try NativeCommand.queueAdd("applemusic:album:99887766", next: true, title: "Sample Album").payload(in: zone)
        #expect(queuePayload.path == ["queue"])
        #expect(queuePayload.body["source_uri"] == .string("applemusic:album:99887766"))
        #expect(queuePayload.body["next"] == .bool(true))
        #expect(queuePayload.body["title"] == .string("Sample Album"))

        let untitled = try NativeCommand.playSource("spotify:track:ABC").payload(in: zone)
        #expect(untitled.body["title"] == nil)
    }
}
