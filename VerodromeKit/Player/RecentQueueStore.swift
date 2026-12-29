import Foundation

public enum RecentQueueKind: String, Codable, Sendable {
    case album
    case playlist
}

public struct RecentQueueEntry: Codable, Sendable, Equatable, Identifiable {
    public var kind: RecentQueueKind
    public var compoundRemoteId: String
    public var title: String
    public var subtitle: String?
    public var artworkToken: String?
    public var playedAt: Date

    public var id: String { "\(kind.rawValue)|\(compoundRemoteId)" }

    public init(
        kind: RecentQueueKind,
        compoundRemoteId: String,
        title: String,
        subtitle: String? = nil,
        artworkToken: String? = nil,
        playedAt: Date = Date()
    ) {
        self.kind = kind
        self.compoundRemoteId = compoundRemoteId
        self.title = title
        self.subtitle = subtitle
        self.artworkToken = artworkToken
        self.playedAt = playedAt
    }
}

/// Last 20 album and playlist queues the user started. Shuffle All and other
/// implicit queues are not recorded — only explicit `record(album:)` / `record(playlist:)`.
@MainActor
public final class RecentQueueStore: ObservableObject {
    public static let shared = RecentQueueStore(
        accountKey: { AccountStore.shared.activeAccountKey()?.storageKey },
        shownAccounts: { LibraryScope.shared.accountKeys }
    )
    public static let limit = 20
    private static let keyPrefix = "recents.albumPlaylistQueues."

    @Published public private(set) var entries: [RecentQueueEntry] = []

    private let defaults: UserDefaults
    private let accountKey: () -> String?
    /// The accounts whose queues are listed together. Each keeps a list of its own.
    private let shownAccounts: () -> [String]

    public init(
        defaults: UserDefaults = .standard,
        accountKey: @escaping () -> String? = { nil },
        shownAccounts: @escaping () -> [String] = { [] }
    ) {
        self.defaults = defaults
        self.accountKey = accountKey
        self.shownAccounts = shownAccounts
        entries = loadShown()
    }

    /// Reads the lists again, for when other accounts are shown than before.
    public func reload() {
        let loaded = loadShown()
        if loaded != entries {
            entries = loaded
        }
    }

    public func record(album: Album) {
        record(
            RecentQueueEntry(
                kind: .album,
                compoundRemoteId: album.compoundRemoteId,
                title: album.title,
                subtitle: album.artistName ?? album.artist?.name,
                artworkToken: album.coverID
            )
        )
    }

    public func record(playlist: Playlist) {
        record(
            RecentQueueEntry(
                kind: .playlist,
                compoundRemoteId: playlist.compoundRemoteId,
                title: playlist.name,
                subtitle: playlist.songCount == 1 ? "1 song" : "\(playlist.songCount) songs",
                artworkToken: playlist.displayCoverID
            )
        )
    }

    public func record(_ entry: RecentQueueEntry) {
        let id = entry.compoundRemoteId.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !id.isEmpty else { return }

        // Its own account's list, whichever ones are on screen.
        let account = ScopedID.accountKey(ofCompoundId: entry.compoundRemoteId) ?? accountKey()
        var next = load(account)
        next.removeAll { $0.id == entry.id }
        var updated = entry
        updated.playedAt = Date()
        next.insert(updated, at: 0)
        if next.count > Self.limit {
            next = Array(next.prefix(Self.limit))
        }
        if let data = try? JSONEncoder().encode(next) {
            defaults.set(data, forKey: Self.storageKey(account))
        }
        reload()
    }

    private func loadShown() -> [RecentQueueEntry] {
        let accounts = shownAccounts()
        guard accounts.count > 1 else { return load(accountKey()) }
        return Array(accounts.flatMap(load).sorted { $0.playedAt > $1.playedAt }.prefix(Self.limit))
    }

    private static func storageKey(_ accountKey: String?) -> String {
        "\(keyPrefix)\(accountKey ?? "none")"
    }

    private func load(_ account: String?) -> [RecentQueueEntry] {
        guard let data = defaults.data(forKey: Self.storageKey(account)),
              let saved = try? JSONDecoder().decode([RecentQueueEntry].self, from: data) else {
            return []
        }
        return saved.prefix(Self.limit).map { entry in
            // Covers kept before there were several accounts are the server's own ids.
            guard let cover = entry.artworkToken, !ScopedID.isSelfContained(cover: cover) else { return entry }
            var entry = entry
            entry.artworkToken = ScopedID.adopt(cover, account: account)
            return entry
        }
    }
}
