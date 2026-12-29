import Combine
import Foundation
import SwiftData

/// Answers "which playlists is this song in?".
///
/// Neither Subsonic nor Ampache exposes a reverse lookup, so the only way to know is to
/// have every playlist's track list and invert it. `PlaylistItem` already holds that,
/// but walking it per lookup would fault a relationship for every row, so the inversion
/// is kept in memory and rebuilt when playlist contents change.
///
/// Only playlists this user can edit are counted. Smart and other-owned playlists can't
/// be added to or removed from, so including them would light up the player's button for
/// a song with no row in the sheet to explain it.
///
/// Rebuilds run on a background context and never on a read. Reading every playlist
/// item in the library takes long enough to drop frames, and it used to land on the main
/// thread in the middle of the player's sheet animation or a membership toggle. A read
/// therefore answers from the last completed build and `version` is bumped when a newer
/// one is ready.
@MainActor
public final class PlaylistMembershipIndex: ObservableObject {
    public static let shared = PlaylistMembershipIndex()

    /// Bumped whenever the mapping changes so SwiftUI re-reads it.
    @Published public private(set) var version = 0

    private var index: [String: Set<String>] = [:]
    private var isStale = true
    /// Bumped on every invalidation, so a build that was already reading the store when
    /// something changed can tell its answer may predate that change.
    private var generation = 0
    private var rebuildTask: Task<Void, Never>?
    /// Optimistic changes whose writes are still in flight. Laid over every build until
    /// the write returns, because a build that read the store first would otherwise put
    /// the old answer back while the server call is still running.
    private var pins: [MembershipKey: Pin] = [:]
    private var nextPinToken = 0
    /// Pairs with a `setMembership` call still running, so their writes go one at a time.
    private var lanes: [MembershipKey: Lane] = [:]

    /// A catalog sync rewrites every playlist's items in turn; waiting this long after
    /// the last change collapses the burst into one build.
    private static let debounceNanoseconds: UInt64 = 150_000_000

    private init() {
        let center = NotificationCenter.default
        center.addObserver(forName: .playlistItemsChanged, object: nil, queue: .main) { [weak self] _ in
            Task { @MainActor in self?.invalidate() }
        }
        center.addObserver(forName: .accountChanged, object: nil, queue: .main) { [weak self] _ in
            Task { @MainActor in self?.reset() }
        }
    }

    // MARK: - Lookup

    /// Ids (`Playlist.scopedId`) of the playlists containing a song (`Song.playableId`).
    public func playlistIds(forSongId songId: String) -> Set<String> {
        rebuildIfNeeded()
        return index[songId] ?? []
    }

    public func isInAnyPlaylist(songId: String) -> Bool {
        rebuildIfNeeded()
        return !(index[songId] ?? []).isEmpty
    }

    public func isMember(songId: String, playlistId: String) -> Bool {
        rebuildIfNeeded()
        return index[songId]?.contains(playlistId) ?? false
    }

    /// When each account's playlist catalog was last pulled by `refresh(forAccount:)`. Adding
    /// a run of songs means calling it once per track, and every pull re-ingests the catalog.
    private var lastCatalogRefresh: [String: Date] = [:]
    private static let catalogRefreshInterval: TimeInterval = 30

    // MARK: - Maintenance

    /// Shows `isMember` immediately, runs `write`, and puts back what the server last had
    /// if it throws.
    ///
    /// The change is held over any rebuild that finishes while `write` is running. Once
    /// it returns the store is authoritative again, and a rebuild is scheduled to confirm.
    ///
    /// Calls for the same pair write one at a time, in the order they were made, so a row
    /// tapped again before the server has answered can flip straight back without two
    /// writes racing — a removal that overtook its add would find nothing to remove. When
    /// a call's turn comes, its write is skipped if a later call has taken over or the
    /// server already has the answer it asks for.
    ///
    /// - Returns: `false` when a later call for the pair took over before this one
    ///   finished. That call is the one whose outcome is shown, and it reports its own.
    /// - Throws: `write`'s error, from the latest call only. An earlier call's failure no
    ///   longer matches what's shown, so the latest call decides whether anything failed.
    @discardableResult
    public func setMembership(
        songId: String,
        playlistId: String,
        isMember: Bool,
        awaiting write: () async throws -> Void
    ) async throws -> Bool {
        let key = MembershipKey(songId: songId, playlistId: playlistId)
        let lane = lanes[key] ?? Lane(confirmed: index[songId]?.contains(playlistId) ?? false)
        lanes[key] = lane
        lane.calls += 1
        defer {
            lane.calls -= 1
            // `reset()` may have replaced it with a lane for another account.
            if lane.calls == 0, lanes[key] === lane { lanes[key] = nil }
        }

        nextPinToken &+= 1
        let token = nextPinToken
        pins[key] = Pin(isMember: isMember, token: token)
        Self.apply(isMember, for: key, to: &index)
        version &+= 1

        await lane.awaitTurn()
        defer { lane.endTurn() }

        // Toggled again while this one waited; the later call does the writing.
        guard pins[key]?.token == token else { return false }
        // An earlier call's write already got the server here, or failed and left it here.
        guard lane.confirmed != isMember else {
            pins[key] = nil
            invalidate()
            return true
        }

        do {
            try await write()
        } catch {
            let isLatest = pins[key]?.token == token
            // Otherwise a later toggle of the same pair owns the answer now; leave it alone.
            if isLatest {
                pins[key] = nil
                Self.apply(lane.confirmed, for: key, to: &index)
                version &+= 1
            }
            invalidate()
            if isLatest { throw error }
            return false
        }
        lane.confirmed = isMember
        let isLatest = pins[key]?.token == token
        if isLatest { pins[key] = nil }
        invalidate()
        return isLatest
    }

    /// Marks the mapping stale and schedules a background rebuild.
    ///
    /// The current answer stays readable until the rebuild lands, so views don't blink
    /// back to "not in any playlist" in between.
    public func invalidate() {
        isStale = true
        generation &+= 1
        scheduleRebuild(after: Self.debounceNanoseconds)
    }

    /// Drops everything. Used on account switch, where the previous account's remote ids
    /// are meaningless and could otherwise collide with the new one's.
    public func reset() {
        index.removeAll()
        pins.removeAll()
        lanes.removeAll()
        isStale = true
        generation &+= 1
        version &+= 1
        scheduleRebuild(after: 0)
    }

    /// Refreshes the account's playlist catalog, then fills in the track lists of playlists
    /// that have never been opened. For a list to add a song from.
    ///
    /// No backend can be asked which playlists hold a given song, so the answer has to be
    /// assembled from each playlist's contents — and `getPlaylists` returns metadata only.
    /// Limiting the pass to playlists with no local items keeps this to roughly the first
    /// time such a list is opened rather than a fan-out on every appearance.
    public func refresh(forAccount key: String?) async {
        let kit = VerodromeKit.shared
        guard let key, let session = kit.session(forAccount: key),
              let syncer = try? await kit.ensureLibrarySyncer(forAccount: key),
              let account = kit.libraryAccount(of: session),
              let storage = kit.storage else { return }

        if lastCatalogRefresh[key].map({ Date().timeIntervalSince($0) >= Self.catalogRefreshInterval }) ?? true,
           let remoteIds = try? await syncer.syncPlaylistCatalog() {
            lastCatalogRefresh[key] = Date()
            _ = try? LibraryPruner.prunePlaylists(
                account: account,
                keepingRemoteIds: Set(remoteIds),
                context: storage.mainContext
            )
        }

        // Read on a fresh background context: the sync above may have added playlists the
        // main one hasn't picked up yet, and those are precisely the ones with nothing
        // cached. Off the main thread because asking a playlist whether it has items loads
        // its whole track list.
        let container = storage.container
        let unsynced = await Task.detached(priority: .utility) {
            Self.playlistsWithoutLocalItems(container: container, accountKey: key)
        }.value
        guard !unsynced.isEmpty else { return }

        await withTaskGroup(of: Void.self) { group in
            var next = unsynced.makeIterator()
            var running = 0
            let maxConcurrent = 4

            while running < maxConcurrent, let id = next.next() {
                group.addTask { try? await syncer.syncPlaylistDown(id: id) }
                running += 1
            }
            while await group.next() != nil {
                guard !Task.isCancelled, let id = next.next() else { continue }
                group.addTask { try? await syncer.syncPlaylistDown(id: id) }
            }
        }
        invalidate()
    }

    private nonisolated static func playlistsWithoutLocalItems(
        container: ModelContainer,
        accountKey: String
    ) -> [String] {
        let context = ModelContext(container)
        let descriptor = FetchDescriptor<Playlist>(
            predicate: #Predicate { $0.isEditable && !$0.isSmart && $0.songCount > 0 }
        )
        let playlists = (try? context.fetch(descriptor)) ?? []
        return playlists
            .filter { $0.accountKey == accountKey && $0.items.isEmpty }
            .map(\.remoteId)
    }

    /// Starts a rebuild if the mapping is stale and none is under way. Never blocks.
    public func rebuildIfNeeded() {
        guard isStale else { return }
        scheduleRebuild(after: 0)
    }

    // MARK: - Rebuild

    private func scheduleRebuild(after delay: UInt64) {
        // A running rebuild notices the bumped generation and goes round again.
        guard rebuildTask == nil else { return }
        rebuildTask = Task { @MainActor [weak self] in
            if delay > 0 { try? await Task.sleep(nanoseconds: delay) }
            await self?.rebuildUntilCurrent()
            self?.rebuildTask = nil
        }
    }

    private func rebuildUntilCurrent() async {
        while isStale {
            // Staleness is only cleared by a rebuild that reached the store. Giving up here
            // rather than caching an empty answer lets the next read try again once the kit
            // has finished launching.
            guard let container = VerodromeKit.shared.storage?.container,
                  AccountStore.shared.activeAccountKey() != nil else { return }
            let filter = LibraryScope.current
            let rejected = LibraryActions.shared.playlistsRejectedByServer
            let startedAt = generation

            let built = await Task.detached(priority: .userInitiated) {
                Self.build(container: container, filter: filter, rejected: rejected)
            }.value
            guard var built else { return }

            guard generation == startedAt else {
                // Something changed while this was reading, possibly after the rows it
                // read. Let the burst settle and read again.
                try? await Task.sleep(nanoseconds: Self.debounceNanoseconds)
                continue
            }
            for (key, pin) in pins {
                Self.apply(pin.isMember, for: key, to: &built)
            }
            isStale = false
            if built != index {
                index = built
                version &+= 1
            }
        }
    }

    /// Reads on a throwaway context rather than the main one. Playlist contents are
    /// rewritten by the ingest actor on its own context, which deletes and recreates every
    /// row; the main context is still holding the copies it just invalidated, and reading
    /// those back gives items whose song no longer resolves. A fresh context has no cache
    /// to be stale and simply reads what is committed.
    private nonisolated static func build(
        container: ModelContainer,
        filter: LibraryFilter,
        rejected: Set<String>
    ) -> [String: Set<String>]? {
        let context = ModelContext(container)
        var descriptor = FetchDescriptor<PlaylistItem>()
        // Without this every row faults its song and its playlist individually, which on a
        // library with a few large playlists is thousands of round trips to the store.
        descriptor.relationshipKeyPathsForPrefetching = [\PlaylistItem.song, \PlaylistItem.playlist]

        guard let items = try? context.fetch(descriptor) else { return nil }
        var index: [String: Set<String>] = [:]
        for item in items {
            guard let songId = item.song?.playableId,
                  let playlist = item.playlist,
                  playlist.isEditable,
                  filter.includesAccount(of: playlist.compoundRemoteId)
            else { continue }
            let playlistId = playlist.scopedId
            guard !rejected.contains(playlistId) else { continue }
            index[songId, default: []].insert(playlistId)
        }
        return index
    }

    private nonisolated static func apply(
        _ isMember: Bool,
        for key: MembershipKey,
        to index: inout [String: Set<String>]
    ) {
        if isMember {
            index[key.songId, default: []].insert(key.playlistId)
        } else {
            index[key.songId]?.remove(key.playlistId)
            if index[key.songId]?.isEmpty == true { index[key.songId] = nil }
        }
    }
}

private struct MembershipKey: Hashable {
    let songId: String
    let playlistId: String
}

private struct Pin {
    let isMember: Bool
    /// Tells a finishing write whether a later toggle of the same pair has taken over.
    let token: Int
}

/// One pair's queue of `setMembership` writes.
@MainActor
private final class Lane {
    /// What the server was last known to have, which is what a failed write puts back.
    var confirmed: Bool
    /// Calls for the pair that haven't returned yet, waiting or writing.
    var calls = 0
    private var isWriting = false
    private var waiting: [CheckedContinuation<Void, Never>] = []

    init(confirmed: Bool) {
        self.confirmed = confirmed
    }

    func awaitTurn() async {
        guard isWriting else {
            isWriting = true
            return
        }
        await withCheckedContinuation { waiting.append($0) }
    }

    /// Hands the turn straight to the next call in line, so one arriving in between
    /// can't jump the queue.
    func endTurn() {
        if waiting.isEmpty {
            isWriting = false
        } else {
            waiting.removeFirst().resume()
        }
    }
}
