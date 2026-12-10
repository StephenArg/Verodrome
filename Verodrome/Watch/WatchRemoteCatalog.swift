import Foundation
import VerodromeKit

/// The library as the Apple Watch remote sees it: a few short lists, and playback that
/// starts from them. Reads the local library only, so it answers quickly and offline.
///
/// Queues are built the way the phone's own screens build them (album order, Hide
/// Explicit, Recently Played), so music started from the wrist behaves the same.
@MainActor
struct WatchRemoteCatalog {
    private var kit: VerodromeKit { .shared }

    var isSignedIn: Bool { account != nil }

    private var account: Account? { try? kit.activeAccount() }
    private var repository: LibraryRepository? { kit.repository() }

    // MARK: - Lists

    func items(for list: WatchBrowseList) -> [WatchItem] {
        let items: [WatchItem]
        switch list {
        case .recentlyPlayed:
            items = recentlyPlayed()
        case .recentlyAdded:
            items = ((try? repository?.fetchAlbums(newestIndexPositive: true)) ?? []).map(Self.item(album:))
        case .playlists:
            items = playlists().map(Self.item(playlist:))
        case .favorites:
            items = favoriteSongs().map(Self.item(song:))
        }
        return Array(items.prefix(WatchRemote.listLimit))
    }

    private func recentlyPlayed() -> [WatchItem] {
        guard let repository else { return [] }
        RecentQueueStore.shared.reload()
        return RecentQueueStore.shared.entries.compactMap { entry in
            switch entry.kind {
            case .album:
                return (try? repository.fetchAlbum(compoundRemoteId: entry.compoundRemoteId))
                    .map(Self.item(album:))
            case .playlist:
                return (try? repository.fetchPlaylist(compoundRemoteId: entry.compoundRemoteId))
                    .map(Self.item(playlist:))
            }
        }
    }

    private func playlists() -> [Playlist] {
        guard let account, let repository else { return [] }
        return (try? repository.fetchPlaylists(account: account)) ?? []
    }

    private func favoriteSongs() -> [Song] {
        guard let account, let repository else { return [] }
        return (try? repository.fetchSongs(account: account, favoritesOnly: true)) ?? []
    }

    private static func item(album: Album) -> WatchItem {
        WatchItem(
            kind: .album,
            remoteId: album.compoundRemoteId,
            title: album.title,
            subtitle: trimmed(album.artistName ?? album.artist?.name)
        )
    }

    private static func item(playlist: Playlist) -> WatchItem {
        WatchItem(
            kind: .playlist,
            remoteId: playlist.compoundRemoteId,
            title: playlist.name,
            subtitle: playlist.songCount == 1 ? "1 song" : "\(playlist.songCount) songs"
        )
    }

    private static func item(song: Song) -> WatchItem {
        WatchItem(
            kind: .song,
            remoteId: song.compoundRemoteId,
            title: song.title,
            subtitle: trimmed(song.artistName ?? song.artist?.name)
        )
    }

    private static func trimmed(_ text: String?) -> String? {
        let value = text?.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
        return value.isEmpty ? nil : value
    }

    // MARK: - Playback

    /// False when the item is gone from the library, or has nothing playable in it.
    func play(_ item: WatchItem, from list: WatchBrowseList) -> Bool {
        switch item.kind {
        case .album:
            return playAlbum(compoundRemoteId: item.remoteId)
        case .playlist:
            return playPlaylist(compoundRemoteId: item.remoteId)
        case .song:
            // Songs are only listed under Favorites; play on through the rest of them.
            let songs = list == .favorites ? favoriteSongs() : []
            guard let index = songs.firstIndex(where: { $0.compoundRemoteId == item.remoteId }) else {
                return false
            }
            let items = songs.map(QueueItem.from)
            return start(items, at: index, origin: .song(items[index].title), trigger: "Watch play favorite")
        }
    }

    private func playAlbum(compoundRemoteId: String) -> Bool {
        guard let album = try? repository?.fetchAlbum(compoundRemoteId: compoundRemoteId) else {
            return false
        }
        let tracks = Self.hidingExplicit(album.songs.sorted {
            ($0.disc ?? 0, $0.track ?? 0) < ($1.disc ?? 0, $1.track ?? 0)
        })
        let items = tracks.map { QueueItem.from($0, albumArtworkId: album.artworkToken) }
        guard !items.isEmpty else { return false }
        RecentQueueStore.shared.record(album: album)
        return start(items, origin: .album(album.title), shuffle: .off, trigger: "Watch play album")
    }

    private func playPlaylist(compoundRemoteId: String) -> Bool {
        guard let playlist = try? repository?.fetchPlaylist(compoundRemoteId: compoundRemoteId) else {
            return false
        }
        let songs = playlist.items.sorted { $0.order < $1.order }.compactMap(\.song)
        guard !songs.isEmpty else { return false }
        RecentQueueStore.shared.record(playlist: playlist)
        return start(
            songs.map(QueueItem.from),
            origin: .playlist(playlist.name),
            shuffle: .off,
            trigger: "Watch play playlist"
        )
    }

    /// The same walk as CarPlay's Shuffle All: a batch from the server's random songs,
    /// or from the local library when the server can't supply one.
    func shuffleAll() async -> Bool {
        if let provider = kit.activeLibrarySyncer as? (any RandomSongProviding) {
            let session = ShuffleAllSession(
                provider: provider,
                resolver: LocalLibrarySongResolver(
                    accountKey: AccountStore.shared.activeAccountKey()?.storageKey
                ),
                ingestor: kit.activeLibraryIngester
            )
            if let items = try? await session.next(count: nil), !items.isEmpty {
                return start(items, shuffle: .off, trigger: "Watch shuffle all")
            }
        }
        guard let account, let songs = try? repository?.fetchSongs(account: account), !songs.isEmpty else {
            return false
        }
        let batch = songs.shuffled().prefix(200).map(QueueItem.from)
        return start(Array(batch), shuffle: .off, trigger: "Watch shuffle all")
    }

    private func start(
        _ items: [QueueItem],
        at index: Int = 0,
        origin: QueueOrigin? = nil,
        shuffle: ShuffleMode? = nil,
        trigger: String
    ) -> Bool {
        guard let player = kit.player, items.indices.contains(index) else { return false }
        PlaybackStartLog.record(trigger, wasPlaying: player.isPlaying)
        // `play` returns only once the first track is buffered. Publish the tapped track
        // now so the watch's Now Playing has a title straight away, as CarPlay does.
        let seed = items[index]
        kit.nowPlayingHandler.update(item: seed, isPlaying: true, elapsed: 0, duration: seed.duration)
        Task {
            await player.play(items: items, startAt: index, shuffle: shuffle, origin: origin)
        }
        return true
    }

    private static func hidingExplicit(_ songs: [Song]) -> [Song] {
        guard SettingsStore.shared.hideExplicitSongs else { return songs }
        return songs.filter { !$0.isLyricsExplicit }
    }

    // MARK: - Now playing

    /// The library song behind the playing item, when it is a song.
    func currentSong() -> Song? {
        guard let item = kit.player?.currentItem, item.kind == .song,
              let account, let repository else { return nil }
        return try? repository.resolveSong(remoteId: item.playableId, account: account)
    }
}
