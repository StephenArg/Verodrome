import AppIntents
import SwiftData
import VerodromeKit

struct PlayPauseIntent: AudioPlaybackIntent {
    static var title: LocalizedStringResource = "Play or Pause"
    static var description = IntentDescription("Toggle playback in Verodrome.")

    func perform() async throws -> some IntentResult {
        let player = try await IntentLibraryPlayback.player()
        await MainActor.run {
            PlaybackStartLog.record("Shortcut/Siri Play or Pause", wasPlaying: player.isPlaying)
            player.togglePlayPause()
        }
        return .result()
    }
}

struct ToggleOfflineIntent: AppIntent {
    static var title: LocalizedStringResource = "Toggle Offline Mode"
    static var description = IntentDescription("Switch offline mode in Verodrome.")

    func perform() async throws -> some IntentResult {
        await MainActor.run {
            let settings = VerodromeKit.shared.settings
            settings.setOfflineMode(!settings.offlineModeEnabled)
        }
        return .result()
    }
}

struct ShufflePlayIntent: AudioPlaybackIntent {
    static var title: LocalizedStringResource = "Shuffle Play"

    @Parameter(title: "Enable Shuffle")
    var enable: Bool

    init() { enable = true }
    init(enable: Bool) { self.enable = enable }

    func perform() async throws -> some IntentResult {
        let player = try await IntentLibraryPlayback.player()
        await MainActor.run { player.setShuffleMode(enable ? .on : .off) }
        return .result()
    }
}

struct LibraryNameEntity: AppEntity {
    static var typeDisplayRepresentation = TypeDisplayRepresentation(name: "Library Item")
    static var defaultQuery = LibraryNameEntityQuery()

    var id: String
    var name: String

    var displayRepresentation: DisplayRepresentation {
        DisplayRepresentation(title: "\(name)")
    }

    init(id: String, name: String) {
        self.id = id
        self.name = name
    }
}

struct LibraryNameEntityQuery: EntityQuery {
    func entities(for identifiers: [LibraryNameEntity.ID]) async throws -> [LibraryNameEntity] {
        identifiers.map { LibraryNameEntity(id: $0, name: $0) }
    }

    func suggestedEntities() async throws -> [LibraryNameEntity] {
        await IntentLibraryPlayback.suggestedNames().map { LibraryNameEntity(id: $0, name: $0) }
    }

    func entities(matching string: String) async throws -> [LibraryNameEntity] {
        let trimmed = string.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else { return try await suggestedEntities() }
        return [LibraryNameEntity(id: trimmed, name: trimmed)]
    }
}

struct PlayAlbumIntent: AudioPlaybackIntent {
    static var title: LocalizedStringResource = "Play Album"
    static var description = IntentDescription("Play an album by name in Verodrome.")

    @Parameter(title: "Album")
    var album: LibraryNameEntity

    init() { album = LibraryNameEntity(id: "", name: "") }
    init(album: LibraryNameEntity) { self.album = album }

    func perform() async throws -> some IntentResult {
        try await IntentLibraryPlayback.playAlbum(named: album.name)
        return .result()
    }
}

struct PlayPlaylistIntent: AudioPlaybackIntent {
    static var title: LocalizedStringResource = "Play Playlist"
    static var description = IntentDescription("Play a playlist by name in Verodrome.")

    @Parameter(title: "Playlist")
    var playlist: LibraryNameEntity

    init() { playlist = LibraryNameEntity(id: "", name: "") }
    init(playlist: LibraryNameEntity) { self.playlist = playlist }

    func perform() async throws -> some IntentResult {
        try await IntentLibraryPlayback.playPlaylist(named: playlist.name)
        return .result()
    }
}

struct PlayArtistIntent: AudioPlaybackIntent {
    static var title: LocalizedStringResource = "Play Artist"
    static var description = IntentDescription("Play songs by an artist in Verodrome.")

    @Parameter(title: "Artist")
    var artist: LibraryNameEntity

    init() { artist = LibraryNameEntity(id: "", name: "") }
    init(artist: LibraryNameEntity) { self.artist = artist }

    func perform() async throws -> some IntentResult {
        try await IntentLibraryPlayback.playArtist(named: artist.name)
        return .result()
    }
}

struct NextTrackIntent: AudioPlaybackIntent {
    static var title: LocalizedStringResource = "Next Track"
    static var description = IntentDescription("Skip to the next track in Verodrome.")

    func perform() async throws -> some IntentResult {
        let player = try await IntentLibraryPlayback.player()
        await MainActor.run {
            PlaybackStartLog.record("Shortcut/Siri Next Track", wasPlaying: player.isPlaying)
            player.next()
        }
        return .result()
    }
}

struct PreviousTrackIntent: AudioPlaybackIntent {
    static var title: LocalizedStringResource = "Previous Track"
    static var description = IntentDescription("Go to the previous track in Verodrome.")

    func perform() async throws -> some IntentResult {
        let player = try await IntentLibraryPlayback.player()
        await MainActor.run {
            PlaybackStartLog.record("Shortcut/Siri Previous Track", wasPlaying: player.isPlaying)
            player.previous()
        }
        return .result()
    }
}

struct FavoriteCurrentIntent: AppIntent {
    static var title: LocalizedStringResource = "Favorite Current Song"
    static var description = IntentDescription("Mark the currently playing song as a favorite.")

    func perform() async throws -> some IntentResult {
        try await IntentLibraryPlayback.favoriteCurrent()
        return .result()
    }
}

@MainActor
enum IntentLibraryPlayback {
    /// The player, once there is one. A shortcut can be what launches the app, without a
    /// window that would start it.
    static func player() async throws -> PlayerFacadeImpl {
        await LibraryStartup.ensureStarted()
        guard let player = VerodromeKit.shared.player as? PlayerFacadeImpl else { throw IntentPlaybackError.notReady }
        return player
    }

    /// The library, for a name that isn't empty.
    private static func library(for name: String) async throws -> (name: String, context: ModelContext) {
        await LibraryStartup.ensureStarted()
        let trimmed = name.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty, AccountStore.shared.activeAccountKey() != nil,
              let context = VerodromeKit.shared.storage?.mainContext else {
            throw IntentPlaybackError.notReady
        }
        return (trimmed, context)
    }

    static func suggestedNames() async -> [String] {
        await LibraryStartup.ensureStarted()
        guard AccountStore.shared.activeAccountKey() != nil,
              let repository = VerodromeKit.shared.repository() else { return [] }
        let filter = LibraryScope.current
        var albums = FetchDescriptor<Album>(sortBy: [SortDescriptor(\.sortTitle)])
        albums.fetchLimit = 12
        var artists = FetchDescriptor<Artist>(sortBy: [SortDescriptor(\.sortName)])
        artists.fetchLimit = 12
        let names = ((try? filter.fetch(albums, in: repository.context)) ?? []).map(\.title)
            + ((try? repository.fetchPlaylists(in: filter)) ?? []).prefix(12).map(\.name)
            + ((try? filter.fetch(artists, in: repository.context)) ?? []).map(\.name)
        var seen = Set<String>()
        return names.filter { seen.insert($0).inserted }
    }

    static func playAlbum(named name: String) async throws {
        let (name, context) = try await library(for: name)
        guard let album = try LibraryNameMatch.album(named: name, in: context) else {
            throw IntentPlaybackError.notFound(name)
        }
        try await play(album)
    }

    static func playPlaylist(named name: String) async throws {
        let (name, context) = try await library(for: name)
        guard let playlist = try LibraryNameMatch.playlist(named: name, in: context) else {
            throw IntentPlaybackError.notFound(name)
        }
        try await play(playlist)
    }

    static func playArtist(named name: String) async throws {
        let (name, context) = try await library(for: name)
        guard let artist = try LibraryNameMatch.artist(named: name, in: context) else {
            throw IntentPlaybackError.notFound(name)
        }
        try await play(artist)
    }

    /// Whatever in the library a spoken name fits best. False when nothing does, or there is
    /// nothing in it to play, so that Siri doesn't announce music that never starts.
    static func playFirstMatch(named name: String) async -> Bool {
        do {
            let (name, context) = try await library(for: name)
            switch try LibraryNameMatch.anything(named: name, in: context) {
            case .artist(let artist): try await play(artist)
            case .album(let album): try await play(album)
            case .playlist(let playlist): try await play(playlist)
            case .song(let song):
                try await start([QueueItem.from(song)], named: song.title, origin: .song(song.title), "song")
            case nil: return false
            }
            return true
        } catch {
            return false
        }
    }

    private static func play(_ album: Album) async throws {
        let items = await CollectionSongs.queueItems(of: album)
        try await start(items, named: album.title, origin: .album(album.title), "album")
        RecentQueueStore.shared.record(album: album)
    }

    private static func play(_ playlist: Playlist) async throws {
        let items = await CollectionSongs.queueItems(of: playlist)
        try await start(items, named: playlist.name, origin: .playlist(playlist.name), "playlist")
        RecentQueueStore.shared.record(playlist: playlist)
    }

    private static func play(_ artist: Artist) async throws {
        func songs() -> [Song] {
            CollectionSongs.shown(ArtistDiscography.songs(of: artist, albums: ArtistDiscography.albums(of: artist)))
        }
        // Siri doesn't wait for a whole discography, only for something to play.
        if songs().isEmpty { await ArtistDiscography.fetchMissingTracks(for: artist) }
        try await start(songs().map(QueueItem.from), named: artist.name, origin: .artist(artist.name), "artist")
    }

    /// Never hands the player an empty queue, which would clear the one it has.
    private static func start(
        _ items: [QueueItem],
        named name: String,
        origin: QueueOrigin,
        _ kind: String
    ) async throws {
        let player = try await player()
        guard !items.isEmpty else { throw IntentPlaybackError.empty(name) }
        PlaybackStartLog.record("Shortcut/Siri play \(kind)", wasPlaying: player.isPlaying)
        Task { await player.play(items: items, startAt: 0, shuffle: nil, origin: origin) }
    }

    static func favoriteCurrent() async throws {
        guard let item = try await player().currentItem, item.kind == .song,
              let song = VerodromeKit.shared.song(playableId: item.playableId) else {
            throw IntentPlaybackError.notReady
        }
        try await LibraryActions.shared.setFavorite(song: song, isFavorite: true)
    }
}

enum IntentPlaybackError: Error, LocalizedError {
    case notReady
    case notFound(String)
    case empty(String)

    var errorDescription: String? {
        switch self {
        case .notReady: "Verodrome is not ready to play."
        case .notFound(let name): "Could not find “\(name)” in your library."
        case .empty(let name): "“\(name)” has nothing to play right now."
        }
    }
}

struct VerodromeShortcuts: AppShortcutsProvider {
    static var appShortcuts: [AppShortcut] {
        AppShortcut(intent: PlayPauseIntent(), phrases: ["\(.applicationName) play pause", "Play or pause \(.applicationName)"])
        AppShortcut(intent: ToggleOfflineIntent(), phrases: ["\(.applicationName) offline mode", "Toggle offline in \(.applicationName)"])
        AppShortcut(intent: ShufflePlayIntent(), phrases: ["\(.applicationName) shuffle", "Shuffle with \(.applicationName)"])
        AppShortcut(intent: PlayAlbumIntent(), phrases: ["Play album \(\.$album) in \(.applicationName)", "\(.applicationName) play album \(\.$album)"])
        AppShortcut(intent: PlayPlaylistIntent(), phrases: ["Play playlist \(\.$playlist) in \(.applicationName)", "\(.applicationName) play playlist \(\.$playlist)"])
        AppShortcut(intent: PlayArtistIntent(), phrases: ["Play artist \(\.$artist) in \(.applicationName)", "\(.applicationName) play artist \(\.$artist)"])
        AppShortcut(intent: NextTrackIntent(), phrases: ["\(.applicationName) next", "Next track in \(.applicationName)"])
        AppShortcut(intent: PreviousTrackIntent(), phrases: ["\(.applicationName) previous", "Previous track in \(.applicationName)"])
        AppShortcut(intent: FavoriteCurrentIntent(), phrases: ["Favorite this song in \(.applicationName)", "\(.applicationName) favorite current"])
    }
}
