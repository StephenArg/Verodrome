import Foundation
import SwiftData

/// One disc of an album.
public struct AlbumDisc: Identifiable {
    public let number: Int
    public let songs: [Song]
    public var id: Int { number }
}

extension Song {
    /// Songs whose tags name no disc count as the first one's.
    public var discNumber: Int { max(1, disc ?? 1) }
}

extension Sequence where Element == Song {
    /// An album's songs from the first disc to the last, each in track order.
    public func inAlbumOrder() -> [Song] {
        listed.sorted { ($0.discNumber, $0.track ?? 0, $0.sortTitle) < ($1.discNumber, $1.track ?? 0, $1.sortTitle) }
    }

    /// The same, split where a new disc begins.
    public func byDisc() -> [AlbumDisc] {
        Dictionary(grouping: listed, by: \.discNumber)
            .sorted { $0.key < $1.key }
            .map { AlbumDisc(number: $0.key, songs: $0.value.inAlbumOrder()) }
    }
}

extension Array where Element == AlbumDisc {
    /// Whether the discs are worth telling apart on screen.
    public var showsDiscs: Bool { count > 1 || (first?.number ?? 1) > 1 }
}

/// What an album, a playlist or a podcast plays, for every place that starts one without
/// opening it first. The library knows a collection before it knows what is in it, so what is
/// missing is fetched from the server of its account.
@MainActor
public enum CollectionSongs {
    private static var kit: VerodromeKit { .shared }

    public static func songs(of album: Album) async -> [Song] {
        let stored = album.songs.listed.count
        if stored == 0 || stored < album.trackCount {
            await fetch(from: album.accountKey, waitsForSignIn: stored == 0) {
                try await $0.sync(albumId: album.remoteId)
            }
            // A context doesn't see what another one wrote to an object until it fetches it.
            _ = try? kit.repository()?.fetchAlbum(compoundRemoteId: album.compoundRemoteId)
        }
        return album.songs.inAlbumOrder()
    }

    public static func songs(of playlist: Playlist) async -> [Song] {
        if playlist.items.isEmpty {
            await fetch(from: playlist.accountKey, waitsForSignIn: true) {
                try await $0.sync(playlistId: playlist.remoteId)
            }
        }
        return (try? kit.repository()?.orderedSongs(of: playlist)) ?? []
    }

    /// Newest first.
    public static func episodes(of podcast: Podcast) async -> [PodcastEpisode] {
        let stored = (try? kit.repository()?.episodes(of: podcast)) ?? []
        if stored.isEmpty {
            await fetch(from: podcast.accountKey, waitsForSignIn: true) {
                try await $0.sync(podcastId: podcast.remoteId)
            }
            return (try? kit.repository()?.episodes(of: podcast)) ?? []
        }
        return stored
    }

    /// The album as a queue, without the songs Hide Explicit Songs leaves out.
    public static func queueItems(of album: Album) async -> [QueueItem] {
        let cover = album.coverID
        return shown(await songs(of: album)).map { QueueItem.from($0, albumArtworkId: cover) }
    }

    /// Every song of the playlist: Hide Explicit Songs leaves playlists alone.
    public static func queueItems(of playlist: Playlist) async -> [QueueItem] {
        await songs(of: playlist).map(QueueItem.from)
    }

    public static func queueItems(of podcast: Podcast) async -> [QueueItem] {
        await episodes(of: podcast).map(QueueItem.from)
    }

    /// `songs` as the lists show them.
    public static func shown(_ songs: [Song]) -> [Song] {
        kit.settings.hideExplicitSongs ? songs.filter { !$0.isLyricsExplicit } : songs
    }

    private static func fetch(
        from account: String?,
        waitsForSignIn: Bool,
        _ sync: (any LibrarySyncer) async throws -> Void
    ) async {
        guard !kit.settings.offlineModeEnabled, kit.networkMonitor.isConnected else { return }
        do {
            let syncer = waitsForSignIn
                ? try await kit.ensureLibrarySyncer(forAccount: account)
                : kit.librarySyncer(forAccount: account)
            if let syncer { try await sync(syncer) }
        } catch {
            await EventLogger.shared.warning("sync", "Couldn't fetch what is in a collection: \(error.localizedDescription)")
        }
    }
}

extension Sequence where Element == PodcastEpisode {
    /// The ones the server still has, by publishing date where it gave one, and otherwise as
    /// it lists them.
    public func newestFirst() -> [PodcastEpisode] {
        filter { $0.remoteStatus == .available }.sorted {
            ($0.publishedAt ?? .distantPast, $0.track ?? 0, $1.sortTitle)
                > ($1.publishedAt ?? .distantPast, $1.track ?? 0, $0.sortTitle)
        }
    }
}
