import Foundation

/// Ids as the app uses them outside the library: in the queue, the caches, downloads, covers.
///
/// Servers hand out ids without regard for each other (Ampache counts from 1), so with
/// several accounts one id can mean two songs. One account, the first one signed in, keeps
/// its server's ids as they are, which is what queues, downloads and caches from before
/// there was more than one hold. The ids of every other account carry a short tag in front.
/// Anything sent to a server takes `remoteId(of:)` first.
public enum ScopedID {
    /// The id for use in the app.
    public static func make(_ remoteId: String, account key: String?) -> String {
        guard let key else { return remoteId }
        return registry.withLock { registry in
            guard let untagged = registry.untaggedAccount, untagged != key else { return remoteId }
            return registry.tag(for: key) + remoteId
        }
    }

    /// The id of a podcast episode for use in the app. Ampache counts songs and episodes each
    /// from 1, so without the mark an episode's cover, lyrics and plays would end up with the
    /// song of the same number. A server gets `episodeId(of:)`.
    public static func makeEpisode(_ remoteId: String, account key: String?) -> String {
        episodeMark + make(remoteId, account: key)
    }

    /// The id its server knows an episode by. Nil for anything else.
    public static func episodeId(of id: String) -> String? {
        guard id.hasPrefix(episodeMark) else { return nil }
        return split(String(id.dropFirst(episodeMark.count))).remoteId
    }

    /// For episodes stored before their ids were marked.
    static func markEpisode(_ id: String) -> String {
        id.hasPrefix(episodeMark) ? id : episodeMark + id
    }

    /// Not a number up front: Ampache would read "12~episode" as 12, and play that song.
    private static let episodeMark = "episode~"

    /// The id its server knows. One of an episode keeps its mark, see `episodeId(of:)`.
    public static func remoteId(of id: String) -> String { split(id).remoteId }

    /// The account an id belongs to (`AccountInfo.Key.storageKey`). Nil while no account has
    /// ever been signed in.
    public static func accountKey(of id: String) -> String? { split(id).account }

    public static func split(_ id: String) -> (account: String?, remoteId: String) {
        if id.hasPrefix(episodeMark) {
            let (account, remoteId) = split(String(id.dropFirst(episodeMark.count)))
            return (account, episodeMark + remoteId)
        }
        return registry.withLock { registry in
            if id.utf8.count > tagLength, id.first == "v" {
                let end = id.index(id.startIndex, offsetBy: tagLength, limitedBy: id.endIndex) ?? id.endIndex
                if let key = registry.accounts[String(id[..<end])] {
                    return (key, String(id[end...]))
                }
            }
            return (registry.untaggedAccount, id)
        }
    }

    /// An id read from something stored for `key` before ids carried tags.
    public static func adopt(_ id: String, account key: String?) -> String {
        guard let key else { return id }
        if id.hasPrefix(episodeMark) {
            return episodeMark + adopt(String(id.dropFirst(episodeMark.count)), account: key)
        }
        let isTagged = registry.withLock { registry in
            _ = registry.tag(for: key)
            return registry.accounts.keys.contains { id.hasPrefix($0) }
        }
        return isTagged ? id : make(id, account: key)
    }

    /// The account a library object belongs to, read off its `compoundRemoteId`. Going through
    /// the `account` relationship instead would load that object for every row.
    public static func accountKey(ofCompoundId id: String) -> String? {
        guard let end = id.range(of: "::") else { return nil }
        let key = id[..<end.lowerBound]
        return key == "global" ? nil : String(key)
    }

    /// A cover id for use in the app. Web addresses and covers read out of a song's own file
    /// are the same whichever account they came with.
    static func makeCover(_ token: String?, account key: String?) -> String? {
        guard let token, !token.isEmpty else { return token }
        if isSelfContained(cover: token) { return token }
        return make(token, account: key)
    }

    static func isSelfContained(cover token: String) -> Bool {
        token.hasPrefix("http://") || token.hasPrefix("https://") || token.hasPrefix("embedded-")
    }

    // MARK: - Accounts

    /// Makes the accounts' tags known, so that ids can be traced back. The first account ever
    /// named here is the one whose ids stay as they are, for as long as the app is installed.
    static func register(accounts keys: [String], untagged preferred: String? = nil, defaults: UserDefaults = .standard) {
        registry.withLock { registry in
            if registry.untaggedAccount == nil {
                registry.untaggedAccount = defaults.string(forKey: untaggedKey)
            }
            if registry.untaggedAccount == nil, let first = preferred ?? keys.first {
                registry.untaggedAccount = first
                defaults.set(first, forKey: untaggedKey)
            }
            for key in keys { _ = registry.tag(for: key) }
        }
    }

    /// Replaces everything known here, for tests. Returns the call that puts it back.
    static func override(untagged: String?, accounts: [String]) -> () -> Void {
        let previous = registry.withLock { registry in
            let previous = registry
            registry = Registry(untaggedAccount: untagged)
            for key in accounts { _ = registry.tag(for: key) }
            return previous
        }
        return { registry.withLock { $0 = previous } }
    }

    static var untaggedAccount: String? { registry.withLock { $0.untaggedAccount } }

    private static let untaggedKey = "com.verodrome.untaggedAccount"
    /// "v", eight hex digits and "~", which no server uses in its ids.
    private static let tagLength = 10
    private static let registry = Locked(Registry())

    private struct Registry {
        var untaggedAccount: String?
        /// Account by tag.
        private(set) var accounts: [String: String] = [:]
        private var tags: [String: String] = [:]

        init(untaggedAccount: String? = nil) { self.untaggedAccount = untaggedAccount }

        mutating func tag(for key: String) -> String {
            if let tag = tags[key] { return tag }
            let tag = "v\(AccountInfo.sha256(key).prefix(8))~"
            tags[key] = tag
            accounts[tag] = key
            return tag
        }
    }

    private final class Locked<Value>: @unchecked Sendable {
        private let lock = NSLock()
        private var value: Value
        init(_ value: Value) { self.value = value }
        func withLock<T>(_ body: (inout Value) -> T) -> T {
            lock.lock()
            defer { lock.unlock() }
            return body(&value)
        }
    }
}

extension Song {
    public var accountKey: String? { ScopedID.accountKey(ofCompoundId: compoundRemoteId) }
    /// The id for the queue, downloads and caches. See `ScopedID`.
    public var playableId: String { ScopedID.make(remoteId, account: accountKey) }
    public var coverID: String? { ScopedID.makeCover(artworkToken, account: accountKey) }
}

extension PodcastEpisode {
    public var accountKey: String? { ScopedID.accountKey(ofCompoundId: compoundRemoteId) }
    public var playableId: String { ScopedID.makeEpisode(remoteId, account: accountKey) }
}

extension Radio {
    public var accountKey: String? { ScopedID.accountKey(ofCompoundId: compoundRemoteId) }
    public var playableId: String { ScopedID.make(remoteId, account: accountKey) }
    public var coverID: String? { ScopedID.makeCover(artworkToken, account: accountKey) }
}

extension Album {
    public var accountKey: String? { ScopedID.accountKey(ofCompoundId: compoundRemoteId) }
    public var coverID: String? { ScopedID.makeCover(artworkToken, account: accountKey) }
}

extension Artist {
    public var accountKey: String? { ScopedID.accountKey(ofCompoundId: compoundRemoteId) }
    public var coverID: String? { ScopedID.makeCover(artworkToken, account: accountKey) }
}

extension Genre {
    public var accountKey: String? { ScopedID.accountKey(ofCompoundId: compoundRemoteId) }
    public var coverID: String? { ScopedID.makeCover(artworkToken, account: accountKey) }
}

extension Podcast {
    public var accountKey: String? { ScopedID.accountKey(ofCompoundId: compoundRemoteId) }
    public var coverID: String? { ScopedID.makeCover(artworkToken, account: accountKey) }
}

extension Playlist {
    public var accountKey: String? { ScopedID.accountKey(ofCompoundId: compoundRemoteId) }
    /// Tells playlists of different accounts apart where only an id is kept.
    public var scopedId: String { ScopedID.make(remoteId, account: accountKey) }
    public var coverID: String? { ScopedID.makeCover(artworkToken, account: accountKey) }
    public var displayCoverID: String? { ScopedID.makeCover(displayArtworkToken, account: accountKey) }
}
