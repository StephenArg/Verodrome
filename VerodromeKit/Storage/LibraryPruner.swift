import Foundation
import SwiftData

/// Best-effort pruning of local entities that no longer appear in a remote id set.
/// Genres are not pruned.
/// Isolation-agnostic: operates on the caller's context, on the caller's executor.
public enum LibraryPruner {
    /// Removes albums (and their uncached songs) whose remote ids are absent from `remoteAlbumIds`.
    /// Skips songs that are downloaded or user-pinned.
    public static func pruneAlbums(
        account: Account,
        keepingRemoteIds remoteAlbumIds: Set<String>,
        context: ModelContext
    ) throws -> Int {
        let accountID = account.persistentModelID
        let albums = try context.fetch(FetchDescriptor<Album>()).filter {
            $0.account?.persistentModelID == accountID
        }
        var removed = 0
        for album in albums where !remoteAlbumIds.contains(album.remoteId) {
            if album.songs.contains(where: \.isKeptOnDevice) { continue }
            for song in album.songs {
                context.delete(song)
            }
            context.delete(album)
            removed += 1
        }
        if removed > 0 { try context.save() }
        return removed
    }

    /// Removes artists whose remote ids are absent from `remoteArtistIds` and that nothing
    /// local still holds. Run after `pruneAlbums`, so artists of removed albums go too.
    public static func pruneArtists(
        account: Account,
        keepingRemoteIds remoteArtistIds: Set<String>,
        context: ModelContext
    ) throws -> Int {
        let accountID = account.persistentModelID
        let artists = try context.fetch(FetchDescriptor<Artist>()).filter {
            $0.account?.persistentModelID == accountID
        }
        var removed = 0
        for artist in artists where !remoteArtistIds.contains(artist.remoteId) && isOrphan(artist) {
            context.delete(artist)
            removed += 1
        }
        if removed > 0 { try context.save() }
        return removed
    }

    /// True when an artist has nothing left to show for it. Songs count because a track's
    /// own artist (a guest) needn't be in the server's artist list, and because downloads
    /// outlive album pruning. Credit roles count because credit-only artists (composers
    /// and the like) come from the full song pass, which a catalog refresh doesn't run.
    static func isOrphan(_ artist: Artist) -> Bool {
        artist.rolesRaw.isEmpty
            && !artist.albums.contains { !$0.isDeleted }
            && !artist.songs.contains { !$0.isDeleted }
    }

    /// Removes playlists whose remote ids are absent from `remotePlaylistIds`.
    public static func prunePlaylists(
        account: Account,
        keepingRemoteIds remotePlaylistIds: Set<String>,
        context: ModelContext
    ) throws -> Int {
        let accountID = account.persistentModelID
        let playlists = try context.fetch(FetchDescriptor<Playlist>()).filter {
            $0.account?.persistentModelID == accountID
        }
        var removed = 0
        for playlist in playlists where !remotePlaylistIds.contains(playlist.remoteId) {
            context.delete(playlist)
            removed += 1
        }
        if removed > 0 {
            try context.save()
            NotificationCenter.default.post(name: .playlistItemsChanged, object: nil)
        }
        return removed
    }

    /// Removes radio stations whose remote ids are absent from `remoteRadioIds`.
    public static func pruneRadios(
        account: Account,
        keepingRemoteIds remoteRadioIds: Set<String>,
        context: ModelContext
    ) throws -> Int {
        let accountID = account.persistentModelID
        let gone = try context.fetch(FetchDescriptor<Radio>()).filter {
            $0.account?.persistentModelID == accountID && !remoteRadioIds.contains($0.remoteId)
        }
        for radio in gone { context.delete(radio) }
        if !gone.isEmpty { try context.save() }
        return gone.count
    }

    /// Removes podcasts whose remote ids are absent from `remotePodcastIds`, with their
    /// episodes. A podcast with a downloaded episode stays.
    public static func prunePodcasts(
        account: Account,
        keepingRemoteIds remotePodcastIds: Set<String>,
        context: ModelContext
    ) throws -> Int {
        let accountID = account.persistentModelID
        let podcasts = try context.fetch(FetchDescriptor<Podcast>()).filter {
            $0.account?.persistentModelID == accountID && !remotePodcastIds.contains($0.remoteId)
        }
        var removed = 0
        for podcast in podcasts {
            let isKept = podcast.episodes.contains {
                $0.relFilePath != nil || $0.isUserPinned || $0.cacheReason == .userDownload
            }
            if isKept { continue }
            for episode in podcast.episodes { context.delete(episode) }
            context.delete(podcast)
            removed += 1
        }
        if removed > 0 { try context.save() }
        return removed
    }
}
