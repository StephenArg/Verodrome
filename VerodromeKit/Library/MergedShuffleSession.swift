import Foundation
import SwiftData

/// Shuffle All over the mixed libraries of several accounts. Each account's server draws its
/// own songs, as many as its part of the whole.
actor MergedShuffleSession: ShuffleBatchSession {
    struct Part {
        let session: any ShuffleBatchSession
        /// How many songs the account has.
        let songCount: Int
    }

    private var parts: [Part]

    init(parts: [Part]) { self.parts = parts }

    func next(count: Int?) async throws -> [QueueItem] {
        let size = max(1, count ?? ShuffleAllSession.defaultBatchSize)
        while !parts.isEmpty {
            let asked = parts
            let total = asked.reduce(0) { $0 + max(1, $1.songCount) }
            let answers = await withTaskGroup(of: (Int, Result<[QueueItem], Error>).self) { group in
                for (index, part) in asked.enumerated() {
                    let share = max(1, size * max(1, part.songCount) / total)
                    group.addTask {
                        do { return (index, .success(try await part.session.next(count: share))) }
                        catch { return (index, .failure(error)) }
                    }
                }
                return await group.reduce(into: [Int: Result<[QueueItem], Error>]()) { $0[$1.0] = $1.1 }
            }
            var items: [QueueItem] = []
            var failure: Error?
            // An account that has handed out all its songs is done. One whose server didn't
            // answer is asked again for the next batch.
            parts = asked.indices.compactMap { index in
                switch answers[index] {
                case .success(let songs):
                    items += songs
                    return songs.isEmpty ? nil : asked[index]
                case .failure(let error):
                    failure = error
                    return asked[index]
                case nil:
                    return asked[index]
                }
            }
            if !items.isEmpty { return items.shuffled() }
            if let failure { throw failure }
        }
        return []
    }
}

/// Starts a Shuffle All for whatever library is on screen.
@MainActor
public enum ShuffleAll {
    /// A walk over the whole library or over what's on disk. Nil when no server has a random
    /// endpoint to walk.
    ///
    /// - Parameter excluding: `QueueItem.playableId`s the walk should never hand out.
    public static func makeSession(
        downloadedOnly: Bool,
        excluding: Set<String> = []
    ) -> (any ShuffleBatchSession)? {
        let kit = VerodromeKit.shared
        let hideExplicit = kit.settings.hideExplicitSongs
        if downloadedOnly {
            return DownloadedShuffleSession(hideExplicit: hideExplicit, excluding: excluding)
        }
        let catalog = LibraryScope.current.catalog
        let parts = kit.visibleSessions.compactMap { session -> MergedShuffleSession.Part? in
            guard catalog.isEmpty || catalog.contains(session.accountKey),
                  let provider = session.librarySyncer as? (any RandomSongProviding) else { return nil }
            return MergedShuffleSession.Part(
                session: ShuffleAllSession(
                    provider: provider,
                    resolver: LocalLibrarySongResolver(accountKey: session.accountKey),
                    ingestor: session.libraryIngester,
                    hideExplicit: hideExplicit,
                    excluding: excluding,
                    accountKey: session.accountKey
                ),
                songCount: songCount(ofAccount: session.accountKey)
            )
        }
        return parts.count > 1 ? MergedShuffleSession(parts: parts) : parts.first?.session
    }

    /// The first songs of a Shuffle All for the car or the Watch, which show no progress and
    /// can't report an error: from the server, or from this device when it can't supply any.
    /// Played with `origin`, the phone goes on with the walk where this ends.
    public static func firstBatch() async -> (items: [QueueItem], origin: QueueOrigin) {
        let kit = VerodromeKit.shared
        let isOffline = kit.settings.offlineModeEnabled || !kit.networkMonitor.isConnected
        if let session = makeSession(downloadedOnly: isOffline),
           let items = try? await session.next(count: nil), !items.isEmpty {
            return (items, .shuffleAll(downloadedOnly: isOffline))
        }
        guard !isOffline, let storage = kit.storage else { return ([], .shuffleAll(downloadedOnly: isOffline)) }
        let filter = LibraryScope.current
        let hideExplicit = kit.settings.hideExplicitSongs
        let items = (try? await storage.backgroundActor.perform { context in
            try context.fetch(FetchDescriptor<Song>())
                .filter { filter.includes($0) && !(hideExplicit && $0.isLyricsExplicit) }
                .shuffled()
                .prefix(200)
                .map(QueueItem.from)
        }) ?? []
        return (items, .shuffleAll(downloadedOnly: false))
    }

    private static func songCount(ofAccount key: String) -> Int {
        guard let context = VerodromeKit.shared.storage?.mainContext else { return 1 }
        return (try? LibraryFilter(catalog: [key]).songCount(in: context)) ?? 1
    }
}
