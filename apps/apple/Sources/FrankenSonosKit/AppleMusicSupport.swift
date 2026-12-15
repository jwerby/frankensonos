import Foundation

public enum PreferredMusicService: String, CaseIterable, Sendable {
    case both
    case appleMusic
    case spotify

    public var title: String {
        switch self {
        case .both: "Both"
        case .appleMusic: "Apple Music"
        case .spotify: "Spotify"
        }
    }

    public var includesAppleMusic: Bool { self != .spotify }
    public var includesSpotify: Bool { self != .appleMusic }
}

public enum AppleMusicContentKind: String, CaseIterable, Sendable {
    case song
    case album
    case playlist

    public var title: String {
        switch self {
        case .song: "Songs"
        case .album: "Albums"
        case .playlist: "Playlists"
        }
    }
}

public struct AppleMusicItem: Identifiable, Equatable, Sendable {
    public let id: String
    public let kind: AppleMusicContentKind
    public let title: String
    public let subtitle: String?
    public let artworkURL: URL?
    public let sourceURI: String

    public init(
        id: String,
        kind: AppleMusicContentKind,
        title: String,
        subtitle: String?,
        artworkURL: URL?,
        sourceURI: String
    ) {
        self.id = id
        self.kind = kind
        self.title = title
        self.subtitle = subtitle
        self.artworkURL = artworkURL
        self.sourceURI = sourceURI
    }
}

public enum AppleMusicURIBuilder: Sendable {
    private static func sanitizedID(_ raw: String?) -> String? {
        guard let raw else { return nil }
        let trimmed = raw.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty, trimmed.utf8.count <= 128 else { return nil }
        let valid = trimmed.utf8.allSatisfy { byte in
            (byte >= 48 && byte <= 57) // 0-9
                || (byte >= 65 && byte <= 90) // A-Z
                || (byte >= 97 && byte <= 122) // a-z
                || byte == 46 // .
                || byte == 45 // -
                || byte == 95 // _
        }
        return valid ? trimmed : nil
    }

    public static func songURI(catalogID: String?, libraryID: String) -> String? {
        if let cleanCatalog = sanitizedID(catalogID), !cleanCatalog.hasPrefix("i.") {
            return "applemusic:track:\(cleanCatalog)"
        }
        guard let cleanLibrary = sanitizedID(libraryID) else { return nil }
        if cleanLibrary.hasPrefix("i.") {
            return "applemusic:librarytrack:\(cleanLibrary)"
        }
        return "applemusic:track:\(cleanLibrary)"
    }

    public static func albumURI(catalogID: String) -> String? {
        guard let clean = sanitizedID(catalogID), !clean.hasPrefix("l.") else { return nil }
        return "applemusic:album:\(clean)"
    }

    public static func playlistURI(globalID: String) -> String? {
        guard let clean = sanitizedID(globalID), !clean.hasPrefix("p.") else { return nil }
        return "applemusic:playlist:\(clean)"
    }

    public static func extractPlayParameterID(from jsonData: Data, keys: [String]) -> String? {
        guard let object = try? JSONSerialization.jsonObject(with: jsonData) as? [String: Any] else {
            return nil
        }
        for key in keys {
            if let value = object[key] as? String, let clean = sanitizedID(value) {
                return clean
            }
            if let number = object[key] as? NSNumber {
                let text = number.stringValue
                if let clean = sanitizedID(text) {
                    return clean
                }
            }
        }
        return nil
    }
}
