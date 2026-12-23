import CryptoKit
import Foundation

/// What a device tells the server about its queue: the songs in order, which one is
/// playing, and how far in.
public struct PlayQueueSnapshot: Sendable, Equatable {
    public var songIds: [String]
    public var currentIndex: Int
    public var positionMs: Int

    public init(songIds: [String], currentIndex: Int, positionMs: Int) {
        self.songIds = songIds
        self.currentIndex = currentIndex
        self.positionMs = positionMs
    }

    /// At most `limit` songs around the playing one. Played songs give way first: `behind`
    /// of them are kept unless there is room for more.
    public func windowed(limit: Int, behind: Int) -> PlayQueueSnapshot {
        guard songIds.count > limit, songIds.indices.contains(currentIndex) else { return self }
        let start = max(0, min(currentIndex - behind, songIds.count - limit))
        return PlayQueueSnapshot(
            songIds: Array(songIds[start..<(start + limit)]),
            currentIndex: currentIndex - start,
            positionMs: positionMs
        )
    }

    /// Short stable stand-in for the whole snapshot, to recognise it when it comes back.
    var fingerprint: String { "\(songsFingerprint)|\(currentIndex)|\(positionMs)" }

    /// The same for the list of songs alone, wherever playback is in it.
    var songsFingerprint: String {
        SHA256.hash(data: Data(songIds.joined(separator: ",").utf8))
            .prefix(16).map { String(format: "%02x", $0) }.joined()
    }
}

/// The queue the server holds for this user, as whichever app saved it last left it.
public struct RemotePlayQueue: Sendable, Equatable {
    public var songs: [IngestSong]
    public var currentIndex: Int
    public var positionMs: Int
    public var changed: Date?
    /// The app that saved it. The same name on every device running that app.
    public var changedBy: String?

    public init(songs: [IngestSong], currentIndex: Int, positionMs: Int, changed: Date? = nil, changedBy: String? = nil) {
        self.songs = songs
        self.currentIndex = currentIndex
        self.positionMs = positionMs
        self.changed = changed
        self.changedBy = changedBy
    }

    public var currentSong: IngestSong? {
        songs.indices.contains(currentIndex) ? songs[currentIndex] : nil
    }

    var snapshot: PlayQueueSnapshot {
        PlayQueueSnapshot(songIds: songs.map(\.id), currentIndex: currentIndex, positionMs: positionMs)
    }
}

/// Backends that keep one play queue per user, for moving between devices.
public protocol PlayQueueSyncing: AnyObject, Sendable {
    /// Replaces the stored queue. Returns what was really sent, which can be a shorter
    /// queue than `snapshot` or carry rewritten ids.
    @discardableResult
    func savePlayQueue(_ snapshot: PlayQueueSnapshot) async throws -> PlayQueueSnapshot
    /// Nil when nothing is stored.
    func fetchPlayQueue() async throws -> RemotePlayQueue?
}
