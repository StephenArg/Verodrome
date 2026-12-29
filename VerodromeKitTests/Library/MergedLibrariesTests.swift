import SwiftData
import XCTest
@testable import VerodromeKit

/// Several accounts on one device: whose ids are whose, and whose library is on screen.
@MainActor
final class MergedLibrariesTests: XCTestCase {
    private var storage: PersistentStorage!
    private var restoreIds: (() -> Void)?

    override func tearDown() {
        restoreIds?()
        restoreIds = nil
        storage = nil
        super.tearDown()
    }

    // MARK: - Ids

    func testFirstAccountKeepsItsIdsAndOthersGetATag() {
        useIds(untagged: "one", accounts: ["one", "two"])
        XCTAssertEqual(ScopedID.make("12", account: "one"), "12")
        let tagged = ScopedID.make("12", account: "two")
        XCTAssertNotEqual(tagged, "12")
        XCTAssertEqual(ScopedID.remoteId(of: tagged), "12")
        XCTAssertEqual(ScopedID.accountKey(of: tagged), "two")
        XCTAssertEqual(ScopedID.remoteId(of: "12"), "12")
        XCTAssertEqual(ScopedID.accountKey(of: "12"), "one")
    }

    func testServerIdsThatLookLikeATagAreLeftAlone() {
        useIds(untagged: "one", accounts: ["one", "two"])
        for id in ["v", "v1234567", "v12345678", "v12345678~", "v12345678~99", "väöü45678~9"] {
            XCTAssertEqual(ScopedID.remoteId(of: id), id)
            XCTAssertEqual(ScopedID.accountKey(of: id), "one", id)
        }
    }

    func testOldIdsAreAdoptedOnce() {
        useIds(untagged: "one", accounts: ["one", "two"])
        let adopted = ScopedID.adopt("12", account: "two")
        XCTAssertEqual(ScopedID.accountKey(of: adopted), "two")
        XCTAssertEqual(ScopedID.adopt(adopted, account: "two"), adopted)
        XCTAssertEqual(ScopedID.adopt("12", account: "one"), "12")
    }

    func testCoversFromTheWebOrTheFileCarryNoTag() {
        useIds(untagged: "one", accounts: ["one", "two"])
        for cover in ["https://a.test/x.jpg", "http://a.test/x.jpg", "embedded-9"] {
            XCTAssertEqual(ScopedID.makeCover(cover, account: "two"), cover)
        }
        XCTAssertNotEqual(ScopedID.makeCover("al-9", account: "two"), "al-9")
        XCTAssertNil(ScopedID.makeCover(nil, account: "two"))
    }

    func testStoredQueueOfASecondAccountIsAdopted() async {
        useIds(untagged: "one", accounts: ["one", "two"])
        let directory = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: directory) }
        var item = QueueItem(playableId: "7", title: "Seven")
        item.artworkId = "al-7"

        for (account, isTagged) in [("one", false), ("two", true)] {
            let store = FilePlayerQueueStore(directory: directory, accountKey: account)
            await store.saveQueue(PersistedPlayerQueue(context: [item]))
            await store.saveUserQueue([item])
            let queue = await store.loadQueue()
            let user = await store.loadUserQueue()
            for loaded in [queue?.context.first, user.first] {
                XCTAssertEqual(loaded?.playableId, ScopedID.make("7", account: account))
                XCTAssertEqual(loaded?.artworkId, ScopedID.make("al-7", account: account))
                XCTAssertEqual(loaded?.playableId != "7", isTagged)
            }
        }
    }

    // MARK: - Filter

    func testFilterShowsOnlyTheAccountsOnScreen() throws {
        let (context, one, two) = try makeAccounts()
        for number in 1...5 {
            context.insert(Song(remoteId: "\(number)", title: "A\(number)", account: one))
            context.insert(Song(remoteId: "\(number)", title: "B\(number)", account: two))
        }
        try context.save()
        let all = FetchDescriptor<Song>(sortBy: [SortDescriptor(\Song.sortTitle)])

        let first = LibraryFilter(catalog: [one.compoundKey])
        XCTAssertEqual(try first.fetch(all, in: context).map(\.title), ["A1", "A2", "A3", "A4", "A5"])
        XCTAssertEqual(try first.songCount(in: context), 5)
        XCTAssertFalse(first.isMixed)

        let second = LibraryFilter(catalog: [two.compoundKey])
        var three = all
        three.fetchLimit = 3
        XCTAssertEqual(try second.fetch(three, in: context).map(\.title), ["B1", "B2", "B3"])

        let both = LibraryFilter(catalog: [one.compoundKey, two.compoundKey])
        XCTAssertEqual(try both.fetch(all, in: context).count, 10)
        XCTAssertTrue(both.isMixed)
    }

    /// The other account's rows can fill whole pages before the first that counts.
    func testLimitedFetchPagesPastTheOtherAccount() throws {
        let (context, one, two) = try makeAccounts()
        for number in 0..<450 {
            context.insert(Song(remoteId: "\(number)", title: String(format: "A%03d", number), account: one))
        }
        for number in 0..<4 {
            context.insert(Song(remoteId: "\(number)", title: "B\(number)", account: two))
        }
        try context.save()
        var descriptor = FetchDescriptor<Song>(sortBy: [SortDescriptor(\Song.sortTitle)])
        descriptor.fetchLimit = 3
        let filter = LibraryFilter(catalog: [two.compoundKey])
        XCTAssertEqual(try filter.fetch(descriptor, in: context).map(\.title), ["B0", "B1", "B2"])
    }

    func testPeopleSharingAServerListItsCatalogOnceAndAllTheirPlaylists() {
        let vera = AccountInfo(serverURL: "https://music.test", username: "vera").key
        let robin = AccountInfo(serverURL: "https://music.test", username: "robin").key
        let other = AccountInfo(serverURL: "https://other.test", username: "vera").key
        let filter = LibraryScope.filter(
            showing: [vera, robin, other],
            stored: [vera.storageKey, robin.storageKey, other.storageKey]
        )
        XCTAssertEqual(filter.catalog, [vera.storageKey, other.storageKey])
        XCTAssertEqual(filter.playlists, [vera.storageKey, robin.storageKey, other.storageKey])
        XCTAssertFalse(filter.includesEverything)
        XCTAssertFalse(filter.includes("\(robin.storageKey)::song::1"))
        XCTAssertTrue(filter.includesAccount(of: "\(robin.storageKey)::song::1"))

        XCTAssertTrue(LibraryScope.filter(showing: [vera], stored: [vera.storageKey]).includesEverything)
        XCTAssertFalse(LibraryScope.filter(showing: [vera], stored: [vera.storageKey, "old"]).includesEverything)
    }

    func testNamesakesAreGroupedOnlyWhileLibrariesAreMixed() {
        let names = ["Alpha", "Beta", "Alpha"]
        XCTAssertEqual(LibraryFilter(catalog: ["a"]).groupedByName(names) { $0 }.count, 3)
        XCTAssertEqual(
            LibraryFilter(catalog: ["a", "b"]).groupedByName(names) { $0 },
            [["Alpha", "Alpha"], ["Beta"]]
        )
    }

    // MARK: - Shuffle All

    func testMergedShuffleAsksEachServerForItsShare() async throws {
        let large = Draws([["a1", "a2"], ["a3"]])
        let small = Draws([["b1"]])
        let session = MergedShuffleSession(parts: [
            .init(session: large, songCount: 300), .init(session: small, songCount: 100)
        ])
        let first = try await session.next(count: 40)
        XCTAssertEqual(Set(first.map(\.playableId)), ["a1", "a2", "b1"])
        XCTAssertEqual(large.asked, [30])
        XCTAssertEqual(small.asked, [10])
        // The small one has nothing left, and the walk goes on without it.
        let second = try await session.next(count: 40)
        XCTAssertEqual(second.map(\.playableId), ["a3"])
        let third = try await session.next(count: 40)
        XCTAssertTrue(third.isEmpty)
        XCTAssertEqual(small.asked.count, 2)
    }

    func testMergedShuffleGoesOnWhileOneServerIsDown() async throws {
        let down = Draws([], error: URLError(.cannotConnectToHost))
        let up = Draws([["b1"]])
        let session = MergedShuffleSession(parts: [
            .init(session: down, songCount: 10), .init(session: up, songCount: 10)
        ])
        let first = try await session.next(count: 10)
        XCTAssertEqual(first.map(\.playableId), ["b1"])
        do {
            _ = try await session.next(count: 10)
            XCTFail("with nothing else left, the failure should be reported")
        } catch { XCTAssertTrue(error is URLError) }
    }

    // MARK: - Recents, downloads, queue

    func testRecentsOfAllShownAccountsAreMixedByDate() {
        useIds(untagged: "one", accounts: ["one", "two"])
        let suite = "MergedLibrariesTests.\(UUID().uuidString)"
        let defaults = UserDefaults(suiteName: suite)!
        defer { defaults.removePersistentDomain(forName: suite) }
        var shown = ["one", "two"]
        let store = RecentQueueStore(defaults: defaults, accountKey: { shown.first }, shownAccounts: { shown })
        for (account, title) in [("one", "First"), ("two", "Second"), ("one", "Third")] {
            store.record(RecentQueueEntry(
                kind: .album, compoundRemoteId: "\(account)::album::\(title)", title: title, artworkToken: "al-1"
            ))
        }
        XCTAssertEqual(store.entries.map(\.title), ["Third", "Second", "First"])
        XCTAssertEqual(store.entries.map(\.artworkToken), ["al-1", ScopedID.make("al-1", account: "two"), "al-1"])

        shown = ["two"]
        store.reload()
        XCTAssertEqual(store.entries.map(\.title), ["Second"])
    }

    func testDownloadsOfASecondAccountAreRenamedOnce() throws {
        let (context, one, two) = try makeAccounts()
        useIds(untagged: one.compoundKey, accounts: [one.compoundKey, two.compoundKey])
        let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        let suite = "MergedLibrariesTests.\(UUID().uuidString)"
        let defaults = UserDefaults(suiteName: suite)!
        defer {
            try? FileManager.default.removeItem(at: root)
            defaults.removePersistentDomain(forName: suite)
        }
        let cache = FilePlayableCache(root: root)
        for (id, account) in [("1", one), ("2", two)] {
            let source = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString + ".mp3")
            try Data(repeating: 1, count: 4096).write(to: source)
            _ = try cache.storePlayable(id: id, kind: .song, from: source, reason: .userDownload)
            let song = Song(remoteId: id, title: id, account: account)
            song.relFilePath = id
            context.insert(song)
        }
        try context.save()

        DownloadOwnerUpgrade.runIfNeeded(context: context, playables: root, lyrics: root, defaults: defaults)
        let upgraded = FilePlayableCache(root: root)
        XCTAssertNotNil(upgraded.fileURL(forPlayableId: "1", kind: .song))
        XCTAssertNil(upgraded.fileURL(forPlayableId: "2", kind: .song))
        XCTAssertNotNil(upgraded.fileURL(forPlayableId: ScopedID.make("2", account: two.compoundKey), kind: .song))
    }

    func testRemovingAnAccountsRowsKeepsThePlayingOne() {
        useIds(untagged: "one", accounts: ["one", "two"])
        let queue = PlayQueueHandler()
        let ids = [("1", "two"), ("2", "one"), ("3", "two"), ("4", "one"), ("5", "two")]
            .map { ScopedID.make($0.0, account: $0.1) }
        queue.replaceContext(with: ids.map { QueueItem(playableId: $0, title: $0) }, startAt: 2)
        queue.removeAll { ScopedID.accountKey(of: $0.playableId) == "two" }
        XCTAssertEqual(queue.contextQueue.map(\.playableId), [ids[1], ids[2], ids[3]])
        XCTAssertEqual(queue.currentItem?.playableId, ids[2])
    }

    // MARK: - Server address

    func testOnlySchemeAndHostIgnoreCapitals() {
        for (typed, stored) in [
            ("HTTPS://Music.Example.com/Navidrome/", "https://music.example.com/Navidrome"),
            ("Music.Example.com/Music", "https://music.example.com/Music"),
            ("http://User:PassWord@Host.test:4533/A?B=C", "http://User:PassWord@host.test:4533/A?B=C"),
            (" https://music.test ", "https://music.test")
        ] {
            XCTAssertEqual(AccountInfo.cleanServerURL(typed), stored)
        }
        XCTAssertEqual(
            AccountInfo(serverURL: "https://music.test/Music", username: "Vera").key,
            AccountInfo(serverURL: "https://MUSIC.test/music", username: "vera").key
        )
    }

    // MARK: - Helpers

    private func useIds(untagged: String, accounts: [String]) {
        restoreIds?()
        restoreIds = ScopedID.override(untagged: untagged, accounts: accounts)
    }

    private func makeAccounts() throws -> (ModelContext, Account, Account) {
        storage = PersistentStorage(inMemory: true)
        let repository = LibraryRepository(storage: storage)
        return (
            repository.context,
            try repository.getOrCreateAccount(
                info: AccountInfo(serverURL: "https://one.test", username: "vera"), apiType: .subsonic
            ),
            try repository.getOrCreateAccount(
                info: AccountInfo(serverURL: "https://two.test", username: "vera"), apiType: .ampache
            )
        )
    }

    /// Hands out its batches one after the other.
    private final class Draws: ShuffleBatchSession, @unchecked Sendable {
        private let lock = NSLock()
        private var batches: [[String]]
        private let error: Error?
        private var _asked: [Int] = []
        var asked: [Int] { lock.withLock { _asked } }

        init(_ batches: [[String]], error: Error? = nil) {
            self.batches = batches
            self.error = error
        }

        func next(count: Int?) async throws -> [QueueItem] {
            let batch = lock.withLock { () -> [String] in
                _asked.append(count ?? 0)
                return batches.isEmpty ? [] : batches.removeFirst()
            }
            if let error { throw error }
            return batch.map { QueueItem(playableId: $0, title: $0) }
        }
    }
}

extension XCTestCase {
    /// Ids as they are before anyone signs in, whoever is signed in to the app the tests run in.
    func useIdsWithoutAccounts() {
        addTeardownBlock(ScopedID.override(untagged: nil, accounts: []))
    }
}
