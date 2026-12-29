import Foundation
import SwiftData

/// Songs the server no longer lists.
///
/// A screen may be holding one of them, and reading an object that has been deleted from the
/// store brings older iOS versions down. So they are left out of every list right away, and
/// deleted as the app next starts, before there is a screen.
public final class RemovedSongs: @unchecked Sendable {
    public static let shared = RemovedSongs(file: URL.applicationSupportDirectory
        .appendingPathComponent("VerodromeRemovedSongs.json"))

    private let file: URL?
    private let lock = NSLock()
    /// `Song.compoundRemoteId`s.
    private var ids: Set<String>

    init(file: URL?) {
        self.file = file
        ids = file.flatMap { try? Data(contentsOf: $0) }
            .flatMap { try? JSONDecoder().decode(Set<String>.self, from: $0) } ?? []
    }

    public var isEmpty: Bool { lock.withLock { ids.isEmpty } }

    var all: Set<String> { lock.withLock { ids } }

    public func contains(_ compoundId: String) -> Bool {
        lock.withLock { ids.contains(compoundId) }
    }

    func add(_ compoundIds: some Sequence<String>) {
        update { $0.formUnion(compoundIds) }
    }

    /// The server lists these again.
    func restore(_ compoundIds: some Sequence<String>) {
        guard !isEmpty else { return }
        update { $0.subtract(compoundIds) }
    }

    private func update(_ change: (inout Set<String>) -> Void) {
        lock.withLock {
            let before = ids.count
            change(&ids)
            guard ids.count != before, let file else { return }
            do {
                try FileManager.default.createDirectory(
                    at: file.deletingLastPathComponent(), withIntermediateDirectories: true
                )
                try JSONEncoder().encode(ids).write(to: file, options: .atomic)
            } catch {
                PlayTrace.error("RemovedSongs", details: error.localizedDescription)
            }
        }
    }

    /// For the app to call before its first screen. What was downloaded in the meantime stays.
    @discardableResult
    public func deleteAll(in context: ModelContext) -> Int {
        let gone = Array(all)
        guard !gone.isEmpty else { return 0 }
        var deleted = 0
        do {
            for start in stride(from: 0, to: gone.count, by: 200) {
                let chunk = Array(gone[start..<min(start + 200, gone.count)])
                let songs = try context.fetch(
                    FetchDescriptor<Song>(predicate: #Predicate<Song> { chunk.contains($0.compoundRemoteId) })
                )
                for song in songs where !song.isKeptOnDevice {
                    for entry in song.playlistItems {
                        if let playlist = entry.playlist { playlist.songCount = max(0, playlist.songCount - 1) }
                        context.delete(entry)
                    }
                    context.delete(song)
                    deleted += 1
                }
            }
            try context.save()
            update { $0.subtract(gone) }
        } catch {
            // They stay hidden, and the next launch tries again.
            context.rollback()
            PlayTrace.error("RemovedSongs", details: error.localizedDescription)
            return 0
        }
        return deleted
    }
}

extension Song {
    /// Downloaded or pinned, so it still plays when its server has forgotten it.
    public var isKeptOnDevice: Bool {
        relFilePath != nil || isUserPinned || cacheReason == .userDownload
    }

    public var isRemoved: Bool { RemovedSongs.shared.contains(compoundRemoteId) }
}

extension Sequence where Element == Song {
    /// Without those the server no longer lists.
    public var listed: [Song] {
        RemovedSongs.shared.isEmpty ? Array(self) : filter { !$0.isRemoved }
    }
}
