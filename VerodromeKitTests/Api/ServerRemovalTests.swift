import SwiftData
import XCTest
@testable import VerodromeKit

/// What the library does about songs, stations and podcasts their server no longer has.
final class ServerRemovalTests: XCTestCase {
    private var storage: PersistentStorage!

    override func setUp() {
        super.setUp()
        storage = PersistentStorage(inMemory: true)
        RemovedSongs.shared.restore(RemovedSongs.shared.all)
    }

    override func tearDown() {
        StubURLProtocol.handler = nil
        RemovedSongs.shared.restore(RemovedSongs.shared.all)
        storage = nil
        super.tearDown()
    }

    // MARK: - Songs

    func testSongMissingFromItsAlbumDisappearsAndComesBack() async throws {
        let syncer = subsonic()
        serve(["getAlbum": Self.album(["1", "2", "3"], count: 3)])
        try await syncer.sync(albumId: "al1")
        XCTAssertEqual(try visibleSongs(), ["1", "2", "3"])

        // Navidrome goes on counting the lost one.
        serve(["getAlbum": Self.album(["1", "3"], count: 3)])
        try await syncer.sync(albumId: "al1")
        XCTAssertEqual(try visibleSongs(), ["1", "3"])
        let context = ModelContext(storage.container)
        let album = try XCTUnwrap(context.fetch(FetchDescriptor<Album>()).first)
        XCTAssertEqual(album.songs.inAlbumOrder().map(\.remoteId), ["1", "3"])
        XCTAssertEqual(album.songs.byDisc().flatMap(\.songs).map(\.remoteId), ["1", "3"])
        XCTAssertEqual(album.trackCount, 2)
        XCTAssertEqual(try LibraryFilter.everything.songCount(in: context), 2)
        // Nothing a screen may be holding has been deleted.
        XCTAssertEqual(try context.fetchCount(FetchDescriptor<Song>()), 3)

        serve(["getAlbum": Self.album(["1", "2", "3"], count: 3)])
        try await syncer.sync(albumId: "al1")
        XCTAssertEqual(try visibleSongs(), ["1", "2", "3"])
    }

    func testAlbumListedWithoutSongsKeepsThem() async throws {
        let syncer = subsonic()
        serve(["getAlbum": Self.album(["1", "2"], count: 2)])
        try await syncer.sync(albumId: "al1")
        serve(["getAlbum": Self.album([], count: 2)])
        try await syncer.sync(albumId: "al1")
        XCTAssertEqual(try visibleSongs(), ["1", "2"])
    }

    func testDownloadedSongStays() async throws {
        let syncer = subsonic()
        serve(["getAlbum": Self.album(["1", "2"], count: 2)])
        try await syncer.sync(albumId: "al1")
        let context = ModelContext(storage.container)
        for song in try context.fetch(FetchDescriptor<Song>()) where song.remoteId == "2" { song.relFilePath = "2.mp3" }
        try context.save()

        serve(["getAlbum": Self.album(["1"], count: 1)])
        // A new syncer, as after a launch: an open context doesn't see what others wrote.
        try await subsonic().sync(albumId: "al1")
        XCTAssertEqual(try visibleSongs(), ["1", "2"])
    }

    @MainActor
    func testRemovedSongsAreDeletedAtTheNextLaunch() async throws {
        let syncer = subsonic()
        serve([
            "getAlbum": Self.album(["1", "2"], count: 2),
            "getPlaylist": #"<playlist id="pl" name="Mix" songCount="2">\#(Self.entry("1"))\#(Self.entry("2"))</playlist>"#
        ])
        try await syncer.sync(albumId: "al1")
        try await syncer.sync(playlistId: "pl")
        serve(["getAlbum": Self.album(["2"], count: 1)])
        try await syncer.sync(albumId: "al1")

        let context = storage.mainContext
        XCTAssertEqual(RemovedSongs.shared.deleteAll(in: context), 1)
        XCTAssertTrue(RemovedSongs.shared.isEmpty)
        XCTAssertEqual(try context.fetch(FetchDescriptor<Song>()).map(\.remoteId), ["2"])
        let playlist = try XCTUnwrap(context.fetch(FetchDescriptor<Playlist>()).first)
        XCTAssertEqual(playlist.items.compactMap(\.song?.remoteId), ["2"])
        XCTAssertEqual(playlist.items.count, 1)
        XCTAssertEqual(playlist.songCount, 1)
    }

    func testRemovedSongsAreRememberedAcrossLaunches() throws {
        let file = FileManager.default.temporaryDirectory
            .appendingPathComponent(UUID().uuidString).appendingPathComponent("removed.json")
        defer { try? FileManager.default.removeItem(at: file.deletingLastPathComponent()) }
        let songs = RemovedSongs(file: file)
        songs.add(["a::song::1", "a::song::2"])
        songs.restore(["a::song::1"])
        XCTAssertEqual(RemovedSongs(file: file).all, ["a::song::2"])
        XCTAssertTrue(RemovedSongs(file: file).contains("a::song::2"))
    }

    // MARK: - The whole library

    /// Navidrome keeps listing songs whose file is gone, and counts them.
    func testNavidromesMissingSongsAreLeftOut() async throws {
        let api = navidrome()
        serve(rows: [("1", false), ("2", false), ("3", false)])
        try await api.syncAllSongs { _ in }
        XCTAssertEqual(try visibleSongs(), ["1", "2", "3"])

        serve(rows: [("1", false), ("2", true), ("3", false)])
        try await api.syncAllSongs { _ in }
        XCTAssertEqual(try visibleSongs(), ["1", "3"])

        serve(rows: [("1", false), ("3", false)])
        try await api.syncAllSongs { _ in }
        XCTAssertEqual(try visibleSongs(), ["1", "3"])
    }

    func testPageFullOfMissingSongsDoesNotEndTheWalk() async throws {
        let rows = (0..<500).map { ("gone\($0)", true) } + [("1", false), ("2", false)]
        serve(rows: rows)
        try await navidrome().syncAllSongs { _ in }
        XCTAssertEqual(try visibleSongs(), ["1", "2"])
    }

    /// A song added or deleted halfway shifts the pages, and one slips through unseen.
    func testWalkThatMissedASongRemovesNothing() async throws {
        let api = navidrome()
        serve(rows: [("1", false), ("2", false)])
        try await api.syncAllSongs { _ in }
        serve(rows: [("1", false)], total: 2)
        try await api.syncAllSongs { _ in }
        XCTAssertEqual(try visibleSongs(), ["1", "2"])
    }

    func testLibraryWithoutAnySongsRemovesNothing() async throws {
        let api = navidrome()
        serve(rows: [("1", false), ("2", false)])
        try await api.syncAllSongs { _ in }
        serve(rows: [("1", true), ("2", true)])
        try await api.syncAllSongs { _ in }
        XCTAssertEqual(try visibleSongs(), ["1", "2"])
    }

    func testListingIsCompleteOnlyWhenEverySongWasSeen() {
        var listing = SongListing()
        XCTAssertFalse(listing.isComplete)
        listing.add(rows: ["1", "2"], songs: ["1"], total: 3)
        XCTAssertFalse(listing.isComplete)
        listing.add(rows: ["2"], songs: ["2"], total: 3)
        XCTAssertFalse(listing.isComplete, "one came twice, so another was skipped")
        listing.add(rows: ["3"], songs: ["3"], total: 3)
        XCTAssertTrue(listing.isComplete)
        listing.add(rows: ["4"], songs: ["4"], total: 4)
        XCTAssertFalse(listing.isComplete, "the library changed meanwhile")

        var uncounted = SongListing()
        uncounted.add(rows: ["1"], songs: ["1"], total: nil)
        XCTAssertFalse(uncounted.isComplete)
    }

    // MARK: - Stations and podcasts

    func testStationsAndPodcastsGoneFromTheServerAreRemoved() async throws {
        let syncer = subsonic()
        serve(Self.catalog.merging([
            "getInternetRadioStations": Self.stations(["r1", "r2"]),
            "getPodcasts": Self.podcasts(["p1", "p2"])
        ]) { $1 })
        try await syncer.syncCatalog { _ in }
        XCTAssertEqual(try stations(), ["r1", "r2"])
        XCTAssertEqual(try podcasts(), ["p1", "p2"])

        serve(Self.catalog.merging([
            "getInternetRadioStations": Self.stations(["r2"]),
            "getPodcasts": Self.podcasts(["p1"])
        ]) { $1 })
        try await syncer.syncCatalog { _ in }
        XCTAssertEqual(try stations(), ["r2"])
        XCTAssertEqual(try podcasts(), ["p1"])

        // A server that has switched them off says nothing about them.
        serve(Self.catalog.merging([
            "getInternetRadioStations": Self.failure, "getPodcasts": Self.failure
        ]) { $1 })
        try await syncer.syncCatalog { _ in }
        XCTAssertEqual(try stations(), ["r2"])
        XCTAssertEqual(try podcasts(), ["p1"])
    }

    func testPodcastEpisodesComeWithTheirPodcast() async throws {
        serve(["getPodcasts": """
        <podcasts><channel id="p1" title="Show" status="completed">\
        <episode id="e1" streamId="s1" title="Old" status="completed" publishDate="2024-02-03T10:00:00Z" duration="60"/>\
        <episode id="e2" streamId="s2" title="New" status="completed" publishDate="2025-02-03T10:00:00Z" duration="60"/>\
        <episode id="e3" title="Not on the server" status="skipped"/>\
        </channel></podcasts>
        """])
        let syncer = subsonic()
        try await syncer.sync(podcastId: "p1")
        let podcast = try XCTUnwrap(ModelContext(storage.container).fetch(FetchDescriptor<Podcast>()).first)
        XCTAssertEqual(podcast.episodes.newestFirst().map(\.remoteId), ["s2", "s1"])
        XCTAssertEqual(podcast.episodeCount, 2)

        serve(["getPodcasts": Self.podcasts(["p1"], title: "Renamed")])
        try await syncer.syncPodcasts()
        serve(["getPodcasts": #"<podcasts><channel id="p1"><episode id="e1" streamId="s1" title="Old"/></channel></podcasts>"#])
        try await syncer.sync(podcastId: "p1")
        let stored = try XCTUnwrap(ModelContext(storage.container).fetch(FetchDescriptor<Podcast>()).first)
        XCTAssertEqual(stored.title, "Renamed", "fetching episodes should leave the name alone")
    }

    func testMusicFoldersOpenWithTheirIndexes() throws {
        let entries = try SubsonicParsers.parseIndexes(data: Data(Self.envelope("""
        <indexes><index name="A"><artist id="d1" name="Alpha"/></index>\
        <index name="B"><artist id="d2" name="Beta"/></index>\
        <child id="s1" title="Loose" artist="Alpha" album="None" duration="61" isDir="false"/>\
        <child id="d3" title="Folder" isDir="true"/></indexes>
        """).utf8))
        XCTAssertEqual(entries.map(\.id), ["d1", "d2", "s1", "d3"])
        XCTAssertEqual(entries.map(\.kind), [.folder, .folder, .song, .folder])
        XCTAssertEqual(entries[2].duration, 61)
    }

    // MARK: - Cancelled syncs, several accounts

    /// Switching accounts mid-sync used to remove the albums the sync hadn't got to yet.
    func testCancelledSyncRemovesNothing() async throws {
        let syncer = subsonic()
        serve(Self.catalog)
        try await syncer.syncCatalog { _ in }
        XCTAssertEqual(try albums(), ["al1", "al2"])

        for method in ["getArtists", "getAlbumList2", "getPodcasts", "getInternetRadioStations"] {
            let started = expectation(description: method)
            serve(Self.catalog.merging(["getAlbumList2": Self.albumList(["al1"])]) { $1 }) { called in
                if called == method {
                    started.fulfill()
                    Thread.sleep(forTimeInterval: 0.1)
                }
            }
            let sync = Task { try await syncer.syncCatalog { _ in } }
            await fulfillment(of: [started], timeout: 5)
            sync.cancel()
            do {
                try await sync.value
                XCTFail("a cancelled sync should say so (\(method))")
            } catch {}
            XCTAssertEqual(try albums(), ["al1", "al2"], method)
        }
    }

    func testGenresCountTheirOwnAccountsAlbums() async throws {
        serve(Self.catalog)
        try await subsonic().syncCatalog { _ in }
        serve(Self.catalog.merging(["getAlbumList2": Self.albumList(["al1"])]) { $1 })
        try await subsonic(username: "robin").syncCatalog { _ in }
        let genres = try ModelContext(storage.container).fetch(FetchDescriptor<Genre>())
        XCTAssertEqual(
            Dictionary(uniqueKeysWithValues: genres.map { ($0.account?.userName ?? "", $0.albumCount) }),
            ["vera": 2, "robin": 1]
        )
    }

    // MARK: - Stored state

    private func visibleSongs() throws -> [String] {
        let context = ModelContext(storage.container)
        return try LibraryFilter.everything
            .fetch(FetchDescriptor<Song>(sortBy: [SortDescriptor(\Song.sortTitle)]), in: context).map(\.remoteId)
    }

    private func albums() throws -> [String] {
        try ModelContext(storage.container).fetch(FetchDescriptor<Album>()).map(\.remoteId).sorted()
    }

    private func stations() throws -> [String] {
        try ModelContext(storage.container).fetch(FetchDescriptor<Radio>()).map(\.remoteId).sorted()
    }

    private func podcasts() throws -> [String] {
        try ModelContext(storage.container).fetch(FetchDescriptor<Podcast>()).map(\.remoteId).sorted()
    }

    // MARK: - Stubbed servers

    private static let address = URL(string: "https://music.test")!

    private var configuration: URLSessionConfiguration {
        let configuration = URLSessionConfiguration.ephemeral
        configuration.protocolClasses = [StubURLProtocol.self]
        return configuration
    }

    private func ingester(_ username: String) -> SwiftDataLibraryIngester {
        SwiftDataLibraryIngester(
            modelContainer: storage.container,
            accountInfo: AccountInfo(serverURL: "https://music.test", username: username),
            apiType: .subsonic
        )
    }

    private func subsonic(username: String = "vera") -> SubsonicLibrarySyncer {
        SubsonicLibrarySyncer(
            server: SubsonicServerApi(baseURL: Self.address, configuration: configuration),
            ingestor: ingester(username)
        )
    }

    private func navidrome() -> SubsonicLibrarySyncer {
        SubsonicLibrarySyncer(
            server: SubsonicServerApi(baseURL: Self.address, configuration: configuration),
            ingestor: ingester("vera"),
            native: NavidromeNativeApi(
                baseURL: Self.address, username: "vera", password: "x", configuration: configuration
            )
        )
    }

    private func serve(_ bodies: [String: String], before: @escaping (String) -> Void = { _ in }) {
        StubURLProtocol.handler = { request in
            let method = request.url!.deletingPathExtension().lastPathComponent
            before(method)
            let body = bodies[method] ?? ""
            return Self.reply(request, body.hasPrefix("<subsonic-response") ? body : Self.envelope(body))
        }
    }

    /// Navidrome's own song list, page by page as asked for.
    private func serve(rows: [(id: String, missing: Bool)], total: Int? = nil) {
        StubURLProtocol.handler = { request in
            let url = request.url!
            if url.path.hasSuffix("/auth/login") { return Self.reply(request, #"{"token":"t"}"#) }
            guard url.path.hasSuffix("/api/song") else { return Self.reply(request, "", status: 500) }
            let query = URLComponents(url: url, resolvingAgainstBaseURL: false)?.queryItems ?? []
            func number(_ name: String) -> Int { query.first { $0.name == name }?.value.flatMap(Int.init) ?? 0 }
            let page = rows.dropFirst(number("_start")).prefix(number("_end") - number("_start"))
            let json = page.map {
                #"{"id":"\#($0.id)","title":"\#($0.id)","albumId":"al1","album":"A","missing":\#($0.missing)}"#
            }
            return Self.reply(
                request, "[\(json.joined(separator: ","))]",
                headers: ["X-Total-Count": String(total ?? rows.count)]
            )
        }
    }

    private static func reply(
        _ request: URLRequest, _ body: String, status: Int = 200, headers: [String: String] = [:]
    ) -> (HTTPURLResponse, Data) {
        (HTTPURLResponse(url: request.url!, statusCode: status, httpVersion: nil, headerFields: headers)!, Data(body.utf8))
    }

    private static func envelope(_ body: String) -> String {
        #"<subsonic-response xmlns="http://subsonic.org/restapi" status="ok" version="1.16.1">\#(body)</subsonic-response>"#
    }

    private static let failure = #"""
    <subsonic-response xmlns="http://subsonic.org/restapi" status="failed" version="1.16.1"><error code="0" message="off"/></subsonic-response>
    """#

    private static func entry(_ id: String) -> String {
        #"<entry id="\#(id)" title="\#(id)" albumId="al1" album="First" track="\#(id)"/>"#
    }

    private static func album(_ songs: [String], count: Int) -> String {
        let list = songs.map { #"<song id="\#($0)" title="\#($0)" albumId="al1" album="First" track="\#($0)"/>"# }
        return #"<album id="al1" name="First" songCount="\#(count)">\#(list.joined())</album>"#
    }

    private static func albumList(_ ids: [String]) -> String {
        "<albumList2>" + ids.map {
            #"<album id="\#($0)" name="\#($0)" artist="Alpha" artistId="ar1" genre="Rock"/>"#
        }.joined() + "</albumList2>"
    }

    private static func stations(_ ids: [String]) -> String {
        "<internetRadioStations>" + ids.map {
            #"<internetRadioStation id="\#($0)" name="\#($0)" streamUrl="https://r.test/\#($0)"/>"#
        }.joined() + "</internetRadioStations>"
    }

    private static func podcasts(_ ids: [String], title: String? = nil) -> String {
        "<podcasts>" + ids.map { #"<channel id="\#($0)" title="\#(title ?? $0)" status="completed"/>"# }.joined()
            + "</podcasts>"
    }

    private static let catalog = [
        "getArtists": #"<artists><index name="A"><artist id="ar1" name="Alpha" albumCount="2"/></index></artists>"#,
        "getAlbumList2": albumList(["al1", "al2"]),
        "getPlaylists": "<playlists/>",
        "getPodcasts": "<podcasts/>",
        "getInternetRadioStations": "<internetRadioStations/>"
    ]
}
