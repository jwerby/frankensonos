#if os(macOS) || os(iOS)
import SwiftUI
import FrankenSonosKit
#if canImport(MusicKit)
import MusicKit
#endif

#if canImport(MusicKit)
@MainActor final class AppleMusicBrowserModel: ObservableObject {
    enum Section: String, CaseIterable, Sendable {
        case search
        case librarySongs
        case libraryAlbums
        case libraryPlaylists

        var title: String {
            switch self {
            case .search: "Catalog"
            case .librarySongs: "Songs"
            case .libraryAlbums: "Albums"
            case .libraryPlaylists: "Playlists"
            }
        }
    }

    @Published var authorizationStatus: MusicAuthorization.Status = MusicAuthorization.currentStatus
    @Published var section: Section = .search
    @Published var searchKind: AppleMusicContentKind = .song
    @Published var query = ""
    @Published var items: [AppleMusicItem] = []
    @Published var loading = false
    @Published var problem: String?
    @Published var actionNotice: String?
    @Published var busyItemID: String?
    private var fetchTask: Task<Void, Never>?

    func refreshAuthorization() {
        authorizationStatus = MusicAuthorization.currentStatus
    }

    func requestAuthorization() {
        Task { @MainActor [weak self] in
            guard let self else { return }
            let status = await MusicAuthorization.request()
            self.authorizationStatus = status
            if status == .authorized && self.section != .search {
                self.loadActiveSection()
            }
        }
    }

    func selectSection(_ next: Section) {
        guard section != next else { return }
        section = next
        problem = nil
        actionNotice = nil
        items = []
        if next != .search && authorizationStatus == .authorized {
            loadActiveSection()
        }
    }

    func selectSearchKind(_ kind: AppleMusicContentKind) {
        guard searchKind != kind else { return }
        searchKind = kind
        if section == .search && !query.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
            loadActiveSection()
        }
    }

    func loadActiveSection() {
        fetchTask?.cancel()
        problem = nil
        actionNotice = nil
        guard authorizationStatus == .authorized else { return }
        let currentSection = section
        let currentKind = searchKind
        let trimmed = query.trimmingCharacters(in: .whitespacesAndNewlines)
        if currentSection == .search && trimmed.isEmpty {
            loading = false
            items = []
            return
        }
        loading = true
        fetchTask = Task { @MainActor [weak self] in
            guard let self else { return }
            defer { self.loading = false }
            do {
                let fetched: [AppleMusicItem]
                switch currentSection {
                case .search:
                    fetched = try await Self.searchCatalog(term: trimmed, kind: currentKind)
                case .librarySongs:
                    fetched = try await Self.fetchLibrarySongs()
                case .libraryAlbums:
                    fetched = try await Self.fetchLibraryAlbums()
                case .libraryPlaylists:
                    fetched = try await Self.fetchLibraryPlaylists()
                }
                guard !Task.isCancelled else { return }
                self.items = fetched
            } catch is CancellationError {
                return
            } catch {
                guard !Task.isCancelled else { return }
                self.problem = error.localizedDescription
            }
        }
    }

    func cancel() {
        fetchTask?.cancel()
        fetchTask = nil
        loading = false
    }

    private static func playParamID(_ parameters: PlayParameters?, keys: [String]) -> String? {
        guard let parameters, let data = try? JSONEncoder().encode(parameters) else { return nil }
        return AppleMusicURIBuilder.extractPlayParameterID(from: data, keys: keys)
    }

    private static func searchCatalog(term: String, kind: AppleMusicContentKind) async throws -> [AppleMusicItem] {
        switch kind {
        case .song:
            var request = MusicCatalogSearchRequest(term: term, types: [Song.self])
            request.limit = 25
            let response = try await request.response()
            return response.songs.compactMap { song in
                guard let uri = AppleMusicURIBuilder.songURI(catalogID: song.id.rawValue, libraryID: song.id.rawValue) else {
                    return nil
                }
                return AppleMusicItem(
                    id: "song:\(song.id.rawValue)",
                    kind: .song,
                    title: song.title,
                    subtitle: [song.artistName, song.albumTitle].compactMap { $0 }.filter { !$0.isEmpty }.joined(separator: " · "),
                    artworkURL: song.artwork?.url(width: 120, height: 120),
                    sourceURI: uri
                )
            }
        case .album:
            var request = MusicCatalogSearchRequest(term: term, types: [Album.self])
            request.limit = 25
            let response = try await request.response()
            return response.albums.compactMap { album in
                guard let uri = AppleMusicURIBuilder.albumURI(catalogID: album.id.rawValue) else { return nil }
                return AppleMusicItem(
                    id: "album:\(album.id.rawValue)",
                    kind: .album,
                    title: album.title,
                    subtitle: album.artistName,
                    artworkURL: album.artwork?.url(width: 120, height: 120),
                    sourceURI: uri
                )
            }
        case .playlist:
            var request = MusicCatalogSearchRequest(term: term, types: [Playlist.self])
            request.limit = 25
            let response = try await request.response()
            return response.playlists.compactMap { playlist in
                guard let uri = AppleMusicURIBuilder.playlistURI(globalID: playlist.id.rawValue) else { return nil }
                return AppleMusicItem(
                    id: "playlist:\(playlist.id.rawValue)",
                    kind: .playlist,
                    title: playlist.name,
                    subtitle: playlist.curatorName,
                    artworkURL: playlist.artwork?.url(width: 120, height: 120),
                    sourceURI: uri
                )
            }
        }
    }

    private static func fetchLibrarySongs() async throws -> [AppleMusicItem] {
        var request = MusicLibraryRequest<Song>()
        request.limit = 50
        let response = try await request.response()
        return response.items.compactMap { song in
            let catalogID = playParamID(song.playParameters, keys: ["catalogId", "id"])
            guard let uri = AppleMusicURIBuilder.songURI(catalogID: catalogID, libraryID: song.id.rawValue) else {
                return nil
            }
            return AppleMusicItem(
                id: "lib-song:\(song.id.rawValue)",
                kind: .song,
                title: song.title,
                subtitle: [song.artistName, song.albumTitle].compactMap { $0 }.filter { !$0.isEmpty }.joined(separator: " · "),
                artworkURL: song.artwork?.url(width: 120, height: 120),
                sourceURI: uri
            )
        }
    }

    private static func fetchLibraryAlbums() async throws -> [AppleMusicItem] {
        var request = MusicLibraryRequest<Album>()
        request.limit = 50
        let response = try await request.response()
        return response.items.compactMap { album in
            let candidate = playParamID(album.playParameters, keys: ["catalogId", "id"]) ?? album.id.rawValue
            guard let uri = AppleMusicURIBuilder.albumURI(catalogID: candidate) else { return nil }
            return AppleMusicItem(
                id: "lib-album:\(album.id.rawValue)",
                kind: .album,
                title: album.title,
                subtitle: album.artistName,
                artworkURL: album.artwork?.url(width: 120, height: 120),
                sourceURI: uri
            )
        }
    }

    private static func fetchLibraryPlaylists() async throws -> [AppleMusicItem] {
        var request = MusicLibraryRequest<Playlist>()
        request.limit = 50
        let response = try await request.response()
        return response.items.compactMap { playlist in
            let candidate = playParamID(playlist.playParameters, keys: ["globalId", "id"]) ?? playlist.id.rawValue
            guard let uri = AppleMusicURIBuilder.playlistURI(globalID: candidate) else { return nil }
            return AppleMusicItem(
                id: "lib-playlist:\(playlist.id.rawValue)",
                kind: .playlist,
                title: playlist.name,
                subtitle: playlist.curatorName,
                artworkURL: playlist.artwork?.url(width: 120, height: 120),
                sourceURI: uri
            )
        }
    }
}

@MainActor struct AppleMusicPanel: View {
    @ObservedObject var bridge: RemoteBridge
    @StateObject private var appleMusic = AppleMusicBrowserModel()
    private var model: RemoteModel { bridge.model }

    var body: some View {
        VStack(alignment: .leading, spacing: 16) {
            if appleMusic.authorizationStatus != .authorized {
                authorizationCard
            } else {
                Picker("Apple Music view", selection: Binding(
                    get: { appleMusic.section },
                    set: { appleMusic.selectSection($0) }
                )) {
                    ForEach(AppleMusicBrowserModel.Section.allCases, id: \.self) { section in
                        Text(section.title).tag(section)
                    }
                }
                .pickerStyle(.segmented)

                if appleMusic.section == .search {
                    searchControls
                }

                if let problem = appleMusic.problem {
                    Label(problem, systemImage: "exclamationmark.circle")
                        .font(.callout).foregroundStyle(.red).textSelection(.enabled)
                        .fixedSize(horizontal: false, vertical: true)
                }
                if let actionNotice = appleMusic.actionNotice {
                    Label(actionNotice, systemImage: "checkmark.circle.fill")
                        .font(.callout).foregroundStyle(RemoteStyle.accent)
                        .fixedSize(horizontal: false, vertical: true)
                }

                if appleMusic.loading {
                    HStack(spacing: 10) {
                        ProgressView().controlSize(.small)
                        Text("Loading Apple Music…").font(.callout).foregroundStyle(.secondary)
                    }
                } else if appleMusic.items.isEmpty {
                    EmptyMusicState(
                        title: appleMusic.section == .search ? "Search Apple Music" : "No playable catalog items",
                        systemImage: "music.note",
                        detail: appleMusic.section == .search
                            ? "Search Apple Music songs, albums, and playlists and send them directly to your selected room."
                            : "Library songs, albums, and playlists backed by Apple Music appear here."
                    )
                } else {
                    LazyVStack(alignment: .leading, spacing: 12) {
                        ForEach(appleMusic.items) { item in
                            itemRow(item)
                        }
                    }
                }
            }
        }
        .onAppear { appleMusic.refreshAuthorization() }
        .onDisappear { appleMusic.cancel() }
    }

    private var authorizationCard: some View {
        VStack(alignment: .leading, spacing: 12) {
            Label("Connect Apple Music", systemImage: "music.note")
                .font(.headline)
            Text(appleMusic.authorizationStatus == .denied
                 ? "Apple Music access is currently denied. Allow Media & Apple Music access for FrankenSonos in Settings."
                 : "Authorize MusicKit to search the Apple Music catalog and browse your Apple Music library.")
                .font(.callout).foregroundStyle(.secondary)
                .fixedSize(horizontal: false, vertical: true)
            if appleMusic.authorizationStatus != .restricted {
                Button("Connect Apple Music", systemImage: "music.note.list") {
                    appleMusic.requestAuthorization()
                }
                .buttonStyle(.borderedProminent).foregroundStyle(RemoteStyle.accentInk)
            }
        }
        .remoteCard()
    }

    private var searchControls: some View {
        VStack(alignment: .leading, spacing: 12) {
            Picker("Apple Music category", selection: Binding(
                get: { appleMusic.searchKind },
                set: { appleMusic.selectSearchKind($0) }
            )) {
                ForEach(AppleMusicContentKind.allCases, id: \.self) { kind in
                    Text(kind.title).tag(kind)
                }
            }
            .pickerStyle(.segmented)

            HStack(spacing: 10) {
                TextField("Search Apple Music", text: $appleMusic.query)
                    .textFieldStyle(.roundedBorder)
                    #if os(iOS)
                    .submitLabel(.search)
                    .autocorrectionDisabled()
                    #endif
                    .onSubmit { appleMusic.loadActiveSection() }
                Button("Search") { appleMusic.loadActiveSection() }
                    .buttonStyle(.bordered)
                    .disabled(appleMusic.query.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty || appleMusic.loading)
            }
        }
    }

    private func itemRow(_ item: AppleMusicItem) -> some View {
        let target = model.selectedZone
        let busy = appleMusic.busyItemID == item.id
        return VStack(alignment: .leading, spacing: 10) {
            HStack(spacing: 12) {
                if let artworkURL = item.artworkURL {
                    AsyncImage(url: artworkURL) { phase in
                        switch phase {
                        case .success(let image):
                            image.resizable().scaledToFill()
                        default:
                            RoundedRectangle(cornerRadius: 8).fill(RemoteStyle.surface)
                        }
                    }
                    .frame(width: 48, height: 48)
                    .clipShape(RoundedRectangle(cornerRadius: 8))
                } else {
                    Image(systemName: item.kind == .album ? "square.stack" : item.kind == .playlist ? "music.note.list" : "music.note")
                        .font(.title3).foregroundStyle(RemoteStyle.accent)
                        .frame(width: 48, height: 48)
                        .background(RemoteStyle.surface, in: RoundedRectangle(cornerRadius: 8))
                }
                VStack(alignment: .leading, spacing: 4) {
                    Text(item.title).font(.headline).lineLimit(2)
                    if let subtitle = item.subtitle, !subtitle.isEmpty {
                        Text(subtitle).font(.subheadline).foregroundStyle(.secondary).lineLimit(1)
                    }
                }
                Spacer(minLength: 0)
            }

            HStack(spacing: 12) {
                Button {
                    dispatch(item, action: .playNow, in: target)
                } label: {
                    Label(busy ? "Sending…" : "Play now", systemImage: "play.fill")
                }
                .buttonStyle(.borderedProminent).foregroundStyle(RemoteStyle.accentInk)

                Menu {
                    Button("Queue next", systemImage: "text.line.first.and.arrowtriangle.forward") {
                        dispatch(item, action: .queueNext, in: target)
                    }
                    Button("Add to end of queue", systemImage: "text.append") {
                        dispatch(item, action: .queueLast, in: target)
                    }
                } label: {
                    Label("Queue", systemImage: "text.badge.plus")
                }
                .buttonStyle(.bordered)
            }
            .disabled(!model.canSchedule || target == nil || appleMusic.busyItemID != nil)
        }
        .remoteCard()
    }

    private enum DispatchAction { case playNow, queueNext, queueLast }

    private func dispatch(_ item: AppleMusicItem, action: DispatchAction, in zone: Zone?) {
        guard let zone else { return }
        appleMusic.problem = nil
        appleMusic.actionNotice = nil
        appleMusic.busyItemID = item.id
        Task { @MainActor in
            defer {
                if appleMusic.busyItemID == item.id { appleMusic.busyItemID = nil }
            }
            do {
                let receipt: CommandReceipt
                switch action {
                case .playNow:
                    receipt = try await model.playSourceImmediately(item.sourceURI, title: item.title, in: zone)
                case .queueNext:
                    receipt = try await model.queueAddImmediately(item.sourceURI, title: item.title, next: true, in: zone)
                case .queueLast:
                    receipt = try await model.queueAddImmediately(item.sourceURI, title: item.title, next: false, in: zone)
                }
                appleMusic.actionNotice = receipt.title
            } catch {
                appleMusic.problem = error.localizedDescription
            }
        }
    }
}
#else
@MainActor struct AppleMusicPanel: View {
    @ObservedObject var bridge: RemoteBridge
    var body: some View {
        EmptyMusicState(title: "Apple Music unavailable", systemImage: "music.note",
                        detail: "MusicKit is not available on this platform.")
    }
}
#endif
#endif
