import Combine
import Foundation
import SwiftData

/// The accounts whose library objects belong on screen. A value, for use on any thread.
public struct LibraryFilter: Sendable, Equatable {
    /// Accounts whose songs, albums, artists and so on are listed, by storage key.
    public let catalog: [String]
    /// Accounts whose playlists are listed.
    public let playlists: [String]
    /// Nothing else is stored, so there is nothing to leave out.
    public let includesEverything: Bool

    public static let everything = LibraryFilter(catalog: [], playlists: [], includesEverything: true)

    public init(catalog: [String], playlists: [String]? = nil, includesEverything: Bool = false) {
        self.catalog = catalog
        self.playlists = playlists ?? catalog
        self.includesEverything = includesEverything
    }

    /// The libraries of more than one server are on screen.
    public var isMixed: Bool { catalog.count > 1 }

    /// `models` with those of one name together, in the order they come in, for artists and
    /// genres that several servers have. As they are while there is one library on screen.
    public func groupedByName<Model>(_ models: [Model], name: (Model) -> String) -> [[Model]] {
        guard isMixed else { return models.map { [$0] } }
        var positions: [String: Int] = [:]
        var groups: [[Model]] = []
        for model in models {
            let key = name(model)
            if let position = positions[key] {
                groups[position].append(model)
            } else {
                positions[key] = groups.count
                groups.append([model])
            }
        }
        return groups
    }

    /// Whether a song, album, artist, … is on screen, going by its `compoundRemoteId`.
    public func includes(_ compoundId: String) -> Bool {
        includesEverything || Self.matches(compoundId, catalog)
    }

    /// Whether an object is one of an account on screen, those included whose catalog isn't
    /// listed because another account of the same server already does. What is downloaded is
    /// each account's own, like its playlists.
    public func includesAccount(of compoundId: String) -> Bool {
        includesEverything || Self.matches(compoundId, playlists)
    }

    /// The accounts to go through for a kind of object.
    public func accounts<Model: LibraryListed>(for _: Model.Type) -> [String] {
        Model.self == Playlist.self ? playlists : catalog
    }

    /// Songs their server no longer has are on nobody's screen.
    public func includes<Model: LibraryListed>(_ model: Model) -> Bool {
        if Model.self == Song.self, RemovedSongs.shared.contains(model.compoundRemoteId) { return false }
        return includesEverything || Self.matches(model.compoundRemoteId, accounts(for: Model.self))
    }

    /// The objects of `descriptor` that are on screen, up to its limit. Which account an object
    /// belongs to is checked here rather than in the store, so any predicate can be used.
    public func fetch<Model: LibraryListed>(
        _ descriptor: FetchDescriptor<Model>,
        in context: ModelContext
    ) throws -> [Model] {
        let takesAll = includesEverything && (Model.self != Song.self || RemovedSongs.shared.isEmpty)
        guard !takesAll else { return try context.fetch(descriptor) }
        guard let limit = descriptor.fetchLimit else { return try context.fetch(descriptor).filter(includes) }
        var page = descriptor
        page.fetchLimit = max(200, limit * 2)
        var found: [Model] = []
        var offset = descriptor.fetchOffset ?? 0
        while found.count < limit {
            page.fetchOffset = offset
            let next = try context.fetch(page)
            found += next.lazy.filter(includes)
            guard next.count == page.fetchLimit else { break }
            offset += next.count
        }
        return Array(found.prefix(limit))
    }

    public func songCount(in context: ModelContext) throws -> Int {
        let removed = RemovedSongs.shared.all.lazy.filter { includes($0) }.count
        guard !includesEverything else { return try context.fetchCount(FetchDescriptor<Song>()) - removed }
        return try catalog.reduce(-removed) { total, key in
            let prefix = "\(key)::"
            return try total + context.fetchCount(FetchDescriptor<Song>(
                predicate: #Predicate { $0.compoundRemoteId.starts(with: prefix) }
            ))
        }
    }

    public func albumCount(in context: ModelContext) throws -> Int {
        guard !includesEverything else { return try context.fetchCount(FetchDescriptor<Album>()) }
        return try catalog.reduce(0) { total, key in
            let prefix = "\(key)::"
            return try total + context.fetchCount(FetchDescriptor<Album>(
                predicate: #Predicate { $0.compoundRemoteId.starts(with: prefix) }
            ))
        }
    }

    private static func matches(_ compoundId: String, _ keys: [String]) -> Bool {
        keys.contains { compoundId.hasPrefix($0) }
    }
}

/// What every library list shows: objects of an account.
public protocol LibraryListed: PersistentModel {
    var compoundRemoteId: String { get }
}

extension Song: LibraryListed {}
extension Album: LibraryListed {}
extension Artist: LibraryListed {}
extension Genre: LibraryListed {}
extension Playlist: LibraryListed {}
extension Podcast: LibraryListed {}
extension PodcastEpisode: LibraryListed {}
extension Radio: LibraryListed {}

/// Decides whose library is on screen: the active account's, or all accounts' together when
/// the user has chosen to mix them.
@MainActor
public final class LibraryScope: ObservableObject {
    public static let shared = LibraryScope()

    /// Where the queue is stored while the libraries are mixed.
    nonisolated static let mergedQueueKey = "merged"

    @Published public private(set) var filter: LibraryFilter = .everything
    /// Every account on screen, the active one first.
    public private(set) var accountKeys: [String] = []
    /// More than one account's library is on screen.
    public private(set) var isMerged = false

    /// The filter for work off the main thread.
    nonisolated public static var current: LibraryFilter { box.value }

    private init() {}

    /// Reads the accounts and the setting again. The app calls this as it starts, so that the
    /// first screen already shows the right library, and the kit when either changes.
    public func refresh() {
        let accounts = AccountStore.shared.allAccounts().map(\.info.key)
        guard let active = AccountStore.shared.activeAccountKey() else {
            apply(accountKeys: [], filter: .everything, isMerged: false)
            return
        }
        ScopedID.register(accounts: accounts.map(\.storageKey), untagged: active.storageKey)
        isMerged = SettingsStore.shared.mergesAccounts && accounts.count > 1
        let shown = isMerged ? [active] + accounts.filter { $0 != active } : [active]
        apply(
            accountKeys: shown.map(\.storageKey),
            filter: Self.filter(showing: shown, stored: storedAccounts()),
            isMerged: isMerged
        )
        RecentQueueStore.shared.reload()
    }

    /// People sharing a server have the same songs there, so its catalog is listed once.
    /// Their playlists are their own.
    nonisolated static func filter(showing accounts: [AccountInfo.Key], stored: Set<String>?) -> LibraryFilter {
        var servers = Set<String>()
        let catalog = accounts.filter { servers.insert($0.serverHash).inserted }.map(\.storageKey)
        return LibraryFilter(
            catalog: catalog,
            playlists: accounts.map(\.storageKey),
            includesEverything: stored.map { $0.isSubset(of: catalog) } ?? false
        )
    }

    /// Accounts with a library on this device, the ones signed out of included.
    private func storedAccounts() -> Set<String>? {
        guard let context = VerodromeKit.shared.storage?.mainContext,
              let accounts = try? context.fetch(FetchDescriptor<Account>()) else { return nil }
        return Set(accounts.map(\.compoundKey))
    }

    private func apply(accountKeys: [String], filter: LibraryFilter, isMerged: Bool) {
        self.accountKeys = accountKeys
        self.isMerged = isMerged
        Self.box.value = filter
        if self.filter != filter { self.filter = filter }
    }

    nonisolated private static let box = Box()

    private final class Box: @unchecked Sendable {
        private let lock = NSLock()
        private var stored: LibraryFilter = .everything
        var value: LibraryFilter {
            get { lock.withLock { stored } }
            set { lock.withLock { stored = newValue } }
        }
    }
}
