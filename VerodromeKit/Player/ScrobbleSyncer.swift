import Foundation

/// A play that counted, on its way to the server.
public struct PendingPlay: Codable, Equatable, Sendable {
    public var id: UUID
    /// The song's id on its server.
    public var playableId: String
    /// The account whose library the song came from (`AccountInfo.Key.storageKey`).
    public var accountKey: String?
    public var date: Date
    public var duration: TimeInterval?

    public init(
        id: UUID = UUID(),
        playableId: String,
        accountKey: String? = nil,
        date: Date = .now,
        duration: TimeInterval? = nil
    ) {
        self.id = id
        self.playableId = playableId
        self.accountKey = accountKey
        self.date = date
        self.duration = duration
    }
}

public protocol ScrobbleUploading: AnyObject, Sendable {
    func upload(_ play: PendingPlay) async throws
}

/// Counts plays and sends them to the server. The ones that can't be sent right away wait
/// in a file, so listening without a connection counts too, also after the app was closed.
@MainActor
public final class ScrobbleSyncer {
    private let uploader: any ScrobbleUploading
    private let timing: @MainActor () -> ScrobbleTiming
    private let file: URL?
    private(set) var pending: [PendingPlay]
    private var armedItemId: String?
    private var hasScrobbledCurrent = false
    private var isFlushing = false
    private var flushAgain = false

    /// Called the moment a play qualifies, before and regardless of the upload, so an
    /// offline listen still counts locally.
    public var onScrobble: (@MainActor (String) -> Void)?

    /// - Parameter file: where plays wait for the server. Nil keeps them in memory only.
    public init(
        uploader: any ScrobbleUploading,
        file: URL? = nil,
        timing: @MainActor @escaping () -> ScrobbleTiming = { .default }
    ) {
        self.uploader = uploader
        self.timing = timing
        self.file = file
        pending = file.flatMap { try? Data(contentsOf: $0) }
            .flatMap { try? JSONDecoder().decode([PendingPlay].self, from: $0) } ?? []
    }

    nonisolated public static var defaultFile: URL {
        URL.applicationSupportDirectory
            .appendingPathComponent("VerodromePlays", isDirectory: true)
            .appendingPathComponent("pending.json")
    }

    /// A song starts from the top. The one before it may have been the same song (Repeat
    /// One, or tapped again), and this is another play of it.
    public func startNewPlay() {
        armedItemId = nil
    }

    public func trackProgress(item: QueueItem?, elapsed: TimeInterval, duration: TimeInterval) {
        guard let item, duration > 0 else { return }
        if armedItemId != item.playableId {
            armedItemId = item.playableId
            hasScrobbledCurrent = false
        }
        guard !hasScrobbledCurrent else { return }
        // Read per-tick rather than per-track: a change mid-track should apply to the
        // track in progress, and a play already reported stays reported either way.
        guard let threshold = timing().threshold(forDuration: duration), elapsed >= threshold else { return }
        hasScrobbledCurrent = true
        let (account, songId) = ScopedID.split(item.playableId)
        pending.append(PendingPlay(playableId: songId, accountKey: account, duration: duration))
        save()
        onScrobble?(item.playableId)
        Task { await flush() }
    }

    /// Sends what is waiting, oldest first.
    public func flush() async {
        guard !isFlushing else {
            flushAgain = true
            return
        }
        isFlushing = true
        defer { isFlushing = false }
        repeat {
            flushAgain = false
            // Accounts whose server can't be reached now. The others don't wait for them.
            var unreachable = Set<String?>()
            for play in pending where !unreachable.contains(play.accountKey) {
                do {
                    try await uploader.upload(play)
                } catch where LibraryMutationSyncer.isRetriableNetworkError(error) {
                    unreachable.insert(play.accountKey)
                    continue
                } catch {
                    // The server's answer to this one play, for example a song it no longer
                    // has. It would answer the same again, and keep the later plays waiting.
                    await EventLogger.shared.warning(
                        "scrobble",
                        "The server refused a play, leaving it out: \(error.localizedDescription)"
                    )
                }
                pending.removeAll { $0.id == play.id }
                save()
            }
        } while flushAgain
    }

    /// Forgets the plays of an account that was removed.
    public func forgetPlays(ofAccount key: String) {
        pending.removeAll { $0.accountKey == key }
        save()
    }

    /// Follows a server that gave its songs new ids.
    public func remapSongIds(_ ids: [String: String], account key: String) {
        guard !ids.isEmpty else { return }
        for index in pending.indices where pending[index].accountKey == key {
            if let new = ids[pending[index].playableId] { pending[index].playableId = new }
        }
        save()
    }

    private func save() {
        guard let file else { return }
        guard !pending.isEmpty else {
            try? FileManager.default.removeItem(at: file)
            return
        }
        try? FileManager.default.createDirectory(at: file.deletingLastPathComponent(), withIntermediateDirectories: true)
        try? JSONEncoder().encode(pending).write(to: file, options: .atomic)
    }
}

/// Sends a play to the server of the account it belongs to.
public final class LibrarySyncerScrobbleUploader: ScrobbleUploading, @unchecked Sendable {
    private let syncer: @MainActor (_ accountKey: String?) -> (any LibrarySyncer)?

    /// - Parameter syncer: nil while that account isn't signed in.
    public init(syncer: @MainActor @escaping (_ accountKey: String?) -> (any LibrarySyncer)?) {
        self.syncer = syncer
    }

    public func upload(_ play: PendingPlay) async throws {
        guard let syncer = await syncer(play.accountKey) else { throw LibrarySyncerError.offline }
        try await syncer.scrobble(playableId: play.playableId, timestamp: play.date, duration: play.duration)
    }
}
