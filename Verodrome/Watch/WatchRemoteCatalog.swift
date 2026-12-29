import Foundation
import VerodromeKit

/// The library as the Apple Watch remote sees it: a few short lists, and playback that
/// starts from them. The lists are read from the local library, so they answer quickly and
/// offline; only an album or playlist that was never opened is fetched before it plays.
///
/// Queues are built the way the phone's own screens build them (album order, Hide
/// Explicit, Recently Played), so music started from the wrist behaves the same.
@MainActor
struct WatchRemoteCatalog {
    private var kit: VerodromeKit { .shared }

    var isSignedIn: Bool { (try? kit.activeAccount()) != nil }

    private var repository: LibraryRepository? { kit.repository() }

    // MARK: - Lists

    func items(for list: WatchBrowseList) -> [WatchItem] {
        let items: [WatchItem]
        switch list {
        case .recentlyPlayed:
            items = recentlyPlayed()
        case .recentlyAdded:
            items = ((try? repository?.fetchNewestAlbums(in: LibraryScope.current)) ?? []).map(Self.item(album:))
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
        (try? repository?.fetchPlaylists(in: LibraryScope.current)) ?? []
    }

    private func favoriteSongs() -> [Song] {
        CollectionSongs.shown((try? repository?.fetchFavoriteSongs(in: LibraryScope.current)) ?? [])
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
    func play(_ item: WatchItem, from list: WatchBrowseList) async -> Bool {
        switch item.kind {
        case .album:
            return await playAlbum(compoundRemoteId: item.remoteId)
        case .playlist:
            return await playPlaylist(compoundRemoteId: item.remoteId)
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

    private func playAlbum(compoundRemoteId: String) async -> Bool {
        guard let album = try? repository?.fetchAlbum(compoundRemoteId: compoundRemoteId) else {
            return false
        }
        let items = await CollectionSongs.queueItems(of: album)
        guard !items.isEmpty else { return false }
        RecentQueueStore.shared.record(album: album)
        return start(items, origin: .album(album.title), shuffle: .off, trigger: "Watch play album")
    }

    private func playPlaylist(compoundRemoteId: String) async -> Bool {
        guard let playlist = try? repository?.fetchPlaylist(compoundRemoteId: compoundRemoteId) else {
            return false
        }
        let items = await CollectionSongs.queueItems(of: playlist)
        guard !items.isEmpty else { return false }
        RecentQueueStore.shared.record(playlist: playlist)
        return start(
            items,
            origin: .playlist(playlist.name),
            shuffle: .off,
            trigger: "Watch play playlist"
        )
    }

    /// The start of an endless walk, which the phone tops up when it is open.
    func shuffleAll() async -> Bool {
        let batch = await ShuffleAll.firstBatch()
        return start(batch.items, origin: batch.origin, shuffle: .off, trigger: "Watch shuffle all")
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

    // MARK: - Now playing

    /// The library song behind the playing item, when it is a song.
    func currentSong() -> Song? {
        guard let item = kit.player?.currentItem, item.kind == .song else { return nil }
        return kit.song(playableId: item.playableId)
    }
}
