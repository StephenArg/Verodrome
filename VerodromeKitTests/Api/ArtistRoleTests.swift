import SwiftData
import XCTest
@testable import VerodromeKit

/// The Artists list filters by credited role (album artists by default, composers for
/// classical libraries, …). Roles come from Navidrome's `participants` on song rows and
/// are applied after a whole bulk song pass.
final class ArtistRoleTests: XCTestCase {
    private func makeIngester(_ storage: PersistentStorage) -> SwiftDataLibraryIngester {
        SwiftDataLibraryIngester(
            modelContainer: storage.container,
            accountInfo: AccountInfo(serverURL: "https://music.example", username: "vera"),
            apiType: .subsonic
        )
    }

    private func artists(_ storage: PersistentStorage) throws -> [String: Artist] {
        let context = ModelContext(storage.container)
        return Dictionary(uniqueKeysWithValues: try context.fetch(FetchDescriptor<Artist>()).map { ($0.remoteId, $0) })
    }

    // MARK: - Decoding

    func testNativeRowDecodesParticipantsByRole() throws {
        let json = """
        [{
          "id": "s1", "title": "Air", "album": "Suite No. 3", "albumId": "al1",
          "artist": "Orchestra", "artistId": "orch",
          "albumArtist": "Orchestra", "albumArtistId": "orch",
          "participants": {
            "artist": [{"id": "orch", "name": "Orchestra"}],
            "albumartist": [{"id": "orch", "name": "Orchestra"}],
            "composer": [{"id": "bach", "name": "J.S. Bach", "subRole": ""}],
            "conductor": [{"id": "cond", "name": "A. Conductor"}]
          }
        }]
        """
        let song = try XCTUnwrap(NavidromeNativeApi.songs(from: Data(json.utf8)).first)
        let participants = try XCTUnwrap(song.participants)
        XCTAssertEqual(participants["composer"], [IngestParticipant(id: "bach", name: "J.S. Bach")])
        XCTAssertEqual(participants["conductor"]?.map(\.id), ["cond"])
        XCTAssertEqual(participants["albumartist"]?.map(\.id), ["orch"])
    }

    /// Pre-0.55 rows have no participants; the flat fields still name the album artist.
    func testNativeRowWithoutParticipantsFallsBackToFlatArtistFields() throws {
        let json = """
        [{"id": "s1", "title": "Song", "artist": "Guest", "artistId": "guest",
          "albumArtist": "Band", "albumArtistId": "band"}]
        """
        let song = try XCTUnwrap(NavidromeNativeApi.songs(from: Data(json.utf8)).first)
        XCTAssertEqual(song.participants?["albumartist"], [IngestParticipant(id: "band", name: "Band")])
        XCTAssertEqual(song.participants?["artist"], [IngestParticipant(id: "guest", name: "Guest")])
    }

    // MARK: - Filter choices

    func testAvailableRolesAlwaysOfferArtistsAndAlbumArtistsThenOnlyPresentRoles() {
        XCTAssertEqual(ArtistRoleFilter.available(in: []), [])
        XCTAssertEqual(
            ArtistRoleFilter.available(in: ["artist", "albumartist", "composer", "lyricist"]),
            [.all, .albumArtists, .composers, .lyricists]
        )
        // Album Artists stays on offer even if no row carries it yet.
        XCTAssertEqual(ArtistRoleFilter.available(in: ["composer"]), [.all, .albumArtists, .composers])
    }

    func testUnavailableRoleFallsBackToEveryone() {
        let options = ArtistRoleFilter.available(in: ["albumartist"])
        XCTAssertEqual(ArtistRoleFilter.composers.effective(in: options), .all)
        XCTAssertEqual(ArtistRoleFilter.albumArtists.effective(in: options), .albumArtists)
        XCTAssertEqual(ArtistRoleFilter.albumArtists.effective(in: []), .all)
    }

    func testScreenTitleIsPlainArtistsUnlessAFilterNarrowsOrWidensIt() {
        let options = ArtistRoleFilter.available(in: ["albumartist", "composer"])
        XCTAssertEqual(ArtistRoleFilter.albumArtists.screenTitle(in: options), "Artists")
        XCTAssertEqual(ArtistRoleFilter.all.screenTitle(in: options), "All Artists")
        XCTAssertEqual(ArtistRoleFilter.composers.screenTitle(in: options), "Composers")
        // A role the library doesn't carry shows everyone, and says so.
        XCTAssertEqual(ArtistRoleFilter.lyricists.screenTitle(in: options), "All Artists")
        // No roles at all (Ampache, plain Subsonic): there is no filter to name.
        XCTAssertEqual(ArtistRoleFilter.albumArtists.screenTitle(in: []), "Artists")
        XCTAssertEqual(ArtistRoleFilter.all.screenTitle(in: []), "Artists")
    }

    func testSortSelectionDefaultsToAlbumArtistsWhenKeyIsMissing() throws {
        let legacy = Data(#"{"artists":"titleAZ"}"#.utf8)
        let decoded = try JSONDecoder().decode(LibrarySortSelection.self, from: legacy)
        XCTAssertEqual(decoded.artistRole, .albumArtists)
    }

    // MARK: - Ingest

    func testApplyArtistRolesTagsExistingAndCreatesCreditOnlyArtists() async throws {
        let storage = PersistentStorage(inMemory: true)
        let ingester = makeIngester(storage)
        let songs = [
            IngestSong(
                id: "s1", title: "Air", albumId: "al1", albumName: "Suite No. 3",
                artistId: "orch", artistName: "Orchestra",
                participants: [
                    "albumartist": [IngestParticipant(id: "orch", name: "Orchestra")],
                    "composer": [IngestParticipant(id: "bach", name: "J.S. Bach")],
                ]
            ),
            IngestSong(
                id: "s2", title: "Gavotte", albumId: "al1", albumName: "Suite No. 3",
                artistId: "orch", artistName: "Orchestra",
                participants: [
                    "albumartist": [IngestParticipant(id: "orch", name: "Orchestra")],
                    "composer": [IngestParticipant(id: "bach", name: "J.S. Bach")],
                ]
            ),
        ]
        try await ingester.ingest(songs: songs)
        var index = ArtistRoleIndex()
        index.add(songs)
        try await ingester.applyArtistRoles(index)

        let stored = try artists(storage)
        XCTAssertEqual(stored["orch"]?.rolesRaw, "|albumartist|")
        let bach = try XCTUnwrap(stored["bach"], "composer-only artist should be created")
        XCTAssertEqual(bach.rolesRaw, "|composer|")
        XCTAssertEqual(bach.songCount, 2)
        XCTAssertEqual(bach.albumCount, 1)

        // The composer's tracks are findable through the song credits.
        let context = ModelContext(storage.container)
        let token = "|bach|"
        let credited = try context.fetch(FetchDescriptor<Song>(
            predicate: #Predicate<Song> { $0.creditsRaw.contains(token) }
        ))
        XCTAssertEqual(Set(credited.map(\.remoteId)), ["s1", "s2"])
    }

    func testApplyArtistRolesClearsRolesNoLongerCredited() async throws {
        let storage = PersistentStorage(inMemory: true)
        let ingester = makeIngester(storage)
        let first = [IngestSong(
            id: "s1", title: "Song", artistId: "a", artistName: "A",
            participants: ["composer": [IngestParticipant(id: "a", name: "A")]]
        )]
        var index = ArtistRoleIndex()
        index.add(first)
        try await ingester.ingest(songs: first)
        try await ingester.applyArtistRoles(index)
        XCTAssertEqual(try artists(storage)["a"]?.rolesRaw, "|composer|")

        var retagged = ArtistRoleIndex()
        retagged.add([IngestSong(
            id: "s1", title: "Song", artistId: "a", artistName: "A",
            participants: ["albumartist": [IngestParticipant(id: "a", name: "A")]]
        )])
        try await ingester.applyArtistRoles(retagged)
        XCTAssertEqual(try artists(storage)["a"]?.rolesRaw, "|albumartist|")
    }

    /// A track's own artist must not take over its album: the album header flipped
    /// between album artist and track credits each time songs were ingested.
    func testSongIngestKeepsTheAlbumArtist() async throws {
        let storage = PersistentStorage(inMemory: true)
        let ingester = makeIngester(storage)
        try await ingester.ingest(albums: [
            IngestAlbum(id: "al1", name: "Victory Garden", artistId: "ytg", artistName: "Young The Giant"),
        ])
        // Classic Subsonic row: no album artist on the song.
        try await ingester.ingest(songs: [
            IngestSong(id: "s1", title: "Evergreen", albumId: "al1", albumName: "Victory Garden",
                       artistId: "credits", artistName: "Young The Giant • Eric Cannata"),
        ])
        // Navidrome bulk row: album artist named explicitly.
        try await ingester.ingest(songs: [
            IngestSong(id: "s2", title: "Bitter Fruit", albumId: "al1", albumName: "Victory Garden",
                       artistId: "credits", artistName: "Young The Giant • Eric Cannata",
                       albumArtistId: "ytg", albumArtistName: "Young The Giant"),
        ])

        let context = ModelContext(storage.container)
        let album = try XCTUnwrap(context.fetch(FetchDescriptor<Album>()).first)
        XCTAssertEqual(album.artistName, "Young The Giant")
        XCTAssertEqual(album.artist?.remoteId, "ytg")
    }

    /// The Artists list's role predicates must translate to SQL; an untranslatable one
    /// raises an exception `try` can't catch.
    @MainActor
    func testRolePredicateShapesFilterInTheStore() throws {
        let storage = PersistentStorage(inMemory: true)
        let repo = LibraryRepository(storage: storage)
        let account = try repo.getOrCreateAccount(
            info: AccountInfo(serverURL: "https://music.example", username: "vera"),
            apiType: .subsonic
        )
        let context = repo.context
        let rows: [(String, String)] = [("Bach", "|composer|"), ("Band", "|albumartist|"), ("Bard", "|albumartist|composer|")]
        for (name, roles) in rows {
            let artist = Artist(remoteId: name, name: name, account: account)
            artist.rolesRaw = roles
            context.insert(artist)
        }
        try context.save()

        let role = "|composer|"
        let search = "ba"
        func names(_ predicate: Predicate<Artist>) throws -> [String] {
            try context.fetch(FetchDescriptor(predicate: predicate, sortBy: [SortDescriptor(\Artist.sortName)])).map(\.name)
        }
        XCTAssertEqual(try names(#Predicate<Artist> { $0.rolesRaw.contains(role) }), ["Bach", "Bard"])
        XCTAssertEqual(
            try names(#Predicate<Artist> { $0.rolesRaw.contains(role) && $0.sortName >= "a" && $0.sortName < "{" }),
            ["Bach", "Bard"]
        )
        XCTAssertEqual(
            try names(#Predicate<Artist> { $0.rolesRaw.contains(role) && $0.name.localizedStandardContains(search) }),
            ["Bach", "Bard"]
        )
        XCTAssertEqual(try names(#Predicate<Artist> { $0.rolesRaw != "" }).count, 3)
    }
}
