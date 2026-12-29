import Foundation
import SwiftData

/// Versions before `ScopedID` named every account's files by the server's id alone. Runs once
/// and renames the downloads of all accounts whose ids carry a tag now.
enum DownloadOwnerUpgrade {
    private static let doneKey = "com.verodrome.downloadsNamedByAccount"

    /// Before the file cache is opened, which reads its list of files only then.
    static func runIfNeeded(context: ModelContext, playables: URL, lyrics: URL, defaults: UserDefaults = .standard) {
        guard !defaults.bool(forKey: doneKey), let untagged = ScopedID.untaggedAccount else { return }
        do {
            let downloaded = try context.fetch(FetchDescriptor<Song>(predicate: #Predicate { $0.relFilePath != nil }))
            let map = renames(downloaded, untagged: untagged)
            if !map.entries.isEmpty {
                try NavidromeIdFileMigrator.apply(
                    map: map,
                    playablesRoot: playables,
                    lyricsRoot: lyrics,
                    artworkRoot: nil
                )
            }
            defaults.set(true, forKey: doneKey)
        } catch {
            // Tried again on the next launch. Until then the songs play from the server.
            PlayTrace.error("DownloadOwnerUpgrade", details: error.localizedDescription)
        }
    }

    /// Where two accounts downloaded the same id there was one file for both. The account
    /// whose ids have no tag keeps it, and the other downloads its song again.
    private static func renames(_ songs: [Song], untagged: String) -> NavidromeIdMap {
        let kept = Set(songs.filter { $0.accountKey == untagged }.map(\.remoteId))
        let moved = songs.filter { $0.accountKey != untagged && !kept.contains($0.remoteId) }
        return NavidromeIdMap(
            toVersion: "",
            entries: moved.map { .init(kind: .song, oldId: $0.remoteId, newId: $0.playableId) }
        )
    }
}
