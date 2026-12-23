import SwiftData
import XCTest
@testable import VerodromeKit

/// Runs the real Subsonic syncer and ingester against a stubbed server, for the ways a
/// catalog sync can end other than well.
final class CatalogSyncSafetyTests: XCTestCase {
    override func tearDown() {
        StubURLProtocol.handler = nil
        super.tearDown()
    }

    /// Navidrome 0.66 reports an empty library as success. Before that it was error 70,
    /// which stopped the sync before anything was pruned.
    func testEmptyServerResponseKeepsTheLocalLibrary() async throws {
        let storage = PersistentStorage(inMemory: true)
        let (syncer, _) = makeSyncer(storage)
        serve(Self.fullLibrary)
        try await syncer.syncCatalog { _ in }
        XCTAssertEqual(try counts(storage), Counts(artists: 1, albums: 2, playlists: 1))

        serve(Self.emptyLibrary)
        do {
            try await syncer.syncCatalog { _ in }
            XCTFail("an empty library should be reported")
        } catch LibrarySyncerError.server(let message) {
            XCTAssertTrue(message.contains("nothing was removed"), message)
        }
        XCTAssertEqual(try counts(storage), Counts(artists: 1, albums: 2, playlists: 1))

        // The library coming back is an ordinary sync again, pruning included.
        serve(Self.fullLibrary.merging(["getAlbumList2": Self.oneAlbum]) { $1 })
        try await syncer.syncCatalog { _ in }
        XCTAssertEqual(try counts(storage), Counts(artists: 1, albums: 1, playlists: 1))
    }

    func testNewAccountOnAnEmptyServerSyncsWithoutAnError() async throws {
        let storage = PersistentStorage(inMemory: true)
        let (syncer, _) = makeSyncer(storage)
        serve(Self.emptyLibrary)
        try await syncer.syncCatalog { _ in }
        XCTAssertEqual(try counts(storage), Counts(artists: 0, albums: 0, playlists: 0))
    }

    /// The batch a failed sync left open used to swallow every later write: ingests only
    /// save when the outermost batch closes, and that one never did.
    func testWritesAfterAFailedSyncAreSaved() async throws {
        let storage = PersistentStorage(inMemory: true)
        let (syncer, ingester) = makeSyncer(storage)
        serve(Self.fullLibrary.merging(["getAlbumList2": Self.serverError]) { $1 })
        do {
            try await syncer.syncCatalog { _ in }
            XCTFail("the album list error should end the sync")
        } catch {}

        try await ingester.ingest(albums: [IngestAlbum(id: "al9", name: "Later", artistId: "ar1", artistName: "Alpha")])
        XCTAssertEqual(try counts(storage).albums, 1)

        serve(Self.fullLibrary)
        try await syncer.syncCatalog { _ in }
        XCTAssertEqual(try counts(storage), Counts(artists: 1, albums: 2, playlists: 1))
        try await ingester.ingest(albums: [IngestAlbum(id: "al9", name: "Later", artistId: "ar1", artistName: "Alpha")])
        XCTAssertEqual(try counts(storage).albums, 3)
    }

    /// Two people sharing a server each keep their own library, also after switching back.
    func testUsersOnOneServerKeepSeparateLibraries() async throws {
        let storage = PersistentStorage(inMemory: true)
        serve(Self.fullLibrary)
        try await makeSyncer(storage).0.syncCatalog { _ in }

        serve(Self.fullLibrary.merging(["getAlbumList2": Self.oneAlbum]) { $1 })
        try await makeSyncer(storage, username: "robin").0.syncCatalog { _ in }
        XCTAssertEqual(try albumTitles(storage), ["vera": ["First", "Second"], "robin": ["First"]])

        serve(Self.fullLibrary)
        try await makeSyncer(storage).0.syncCatalog { _ in }
        XCTAssertEqual(try albumTitles(storage), ["vera": ["First", "Second"], "robin": ["First"]])
    }

    // MARK: - Helpers

    private func albumTitles(_ storage: PersistentStorage) throws -> [String: [String]] {
        let accounts = try ModelContext(storage.container).fetch(FetchDescriptor<Account>())
        return Dictionary(uniqueKeysWithValues: accounts.map { ($0.userName, $0.albums.map(\.title).sorted()) })
    }

    private struct Counts: Equatable {
        var artists: Int
        var albums: Int
        var playlists: Int
    }

    /// Read through a context of its own, so only what was saved counts.
    private func counts(_ storage: PersistentStorage) throws -> Counts {
        let context = ModelContext(storage.container)
        return Counts(
            artists: try context.fetchCount(FetchDescriptor<Artist>()),
            albums: try context.fetchCount(FetchDescriptor<Album>()),
            playlists: try context.fetchCount(FetchDescriptor<Playlist>())
        )
    }

    private func makeSyncer(
        _ storage: PersistentStorage,
        username: String = "vera"
    ) -> (SubsonicLibrarySyncer, SwiftDataLibraryIngester) {
        let config = URLSessionConfiguration.ephemeral
        config.protocolClasses = [StubURLProtocol.self]
        let ingester = SwiftDataLibraryIngester(
            modelContainer: storage.container,
            accountInfo: AccountInfo(serverURL: "https://music.test", username: username),
            apiType: .subsonic
        )
        let server = SubsonicServerApi(baseURL: URL(string: "https://music.test")!, configuration: config)
        return (SubsonicLibrarySyncer(server: server, ingestor: ingester), ingester)
    }

    /// Answers each method with its body from `bodies`, and an empty success otherwise.
    private func serve(_ bodies: [String: String]) {
        StubURLProtocol.handler = { request in
            let method = request.url!.deletingPathExtension().lastPathComponent
            let body = bodies[method] ?? ""
            let xml = body.hasPrefix("<subsonic-response")
                ? body
                : #"<subsonic-response xmlns="http://subsonic.org/restapi" status="ok" version="1.16.1">\#(body)</subsonic-response>"#
            let response = HTTPURLResponse(
                url: request.url!, statusCode: 200, httpVersion: nil,
                headerFields: ["Content-Type": "text/xml"]
            )!
            return (response, Data(xml.utf8))
        }
    }

    private static let oneAlbum = """
    <albumList2><album id="al1" name="First" artist="Alpha" artistId="ar1"/></albumList2>
    """

    private static let fullLibrary = [
        "getArtists": #"<artists><index name="A"><artist id="ar1" name="Alpha" albumCount="2"/></index></artists>"#,
        "getAlbumList2": """
        <albumList2><album id="al1" name="First" artist="Alpha" artistId="ar1"/>\
        <album id="al2" name="Second" artist="Alpha" artistId="ar1"/></albumList2>
        """,
        "getPlaylists": #"<playlists><playlist id="pl1" name="Mix" songCount="0"/></playlists>"#
    ]

    /// What 0.66 sends to a user with no library, or before the first scan.
    private static let emptyLibrary = [
        "getArtists": #"<artists ignoredArticles="The El La" lastModified="0"/>"#,
        "getAlbumList2": "<albumList2/>",
        "getPlaylists": "<playlists/>"
    ]

    private static let serverError = """
    <subsonic-response xmlns="http://subsonic.org/restapi" status="failed" version="1.16.1">\
    <error code="0" message="internal error"/></subsonic-response>
    """
}
