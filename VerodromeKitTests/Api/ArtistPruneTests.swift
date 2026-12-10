import SwiftData
import XCTest
@testable import VerodromeKit

/// A full sync removes artists the server no longer has. It used to remove only albums
/// and playlists, so a deleted artist stayed in the Artists list with its old counts.
final class ArtistPruneTests: XCTestCase {
    private func makeIngester(_ storage: PersistentStorage) -> SwiftDataLibraryIngester {
        SwiftDataLibraryIngester(
            modelContainer: storage.container,
            accountInfo: AccountInfo(serverURL: "https://music.example", username: "vera"),
            apiType: .subsonic
        )
    }

    private func artistIds(_ storage: PersistentStorage) throws -> Set<String> {
        let context = ModelContext(storage.container)
        return Set(try context.fetch(FetchDescriptor<Artist>()).map(\.remoteId))
    }

    /// The catalog half of Sync Now: artist list, album list, then the prune.
    private func catalogSync(
        _ ingester: SwiftDataLibraryIngester,
        artists: [IngestArtist],
        albums: [IngestAlbum]
    ) async throws {
        try await ingester.beginSync()
        try await ingester.ingest(artists: artists)
        try await ingester.ingest(albums: albums)
        try await ingester.finishSync()
    }

    private let alpha = IngestArtist(id: "ar1", name: "Alpha")
    private let beta = IngestArtist(id: "ar2", name: "Beta")
    private let alphaAlbum = IngestAlbum(id: "al1", name: "First", artistId: "ar1", artistName: "Alpha")
    private let betaAlbum = IngestAlbum(id: "al2", name: "Second", artistId: "ar2", artistName: "Beta")

    private func ingestTracks(_ ingester: SwiftDataLibraryIngester) async throws {
        try await ingester.ingest(songs: [
            IngestSong(id: "s1", title: "One", albumId: "al1", albumName: "First", artistId: "ar1", artistName: "Alpha"),
            IngestSong(id: "s2", title: "Two", albumId: "al2", albumName: "Second", artistId: "ar2", artistName: "Beta"),
        ])
    }

    func testSyncRemovesAnArtistTheServerDropped() async throws {
        let storage = PersistentStorage(inMemory: true)
        let ingester = makeIngester(storage)
        try await catalogSync(ingester, artists: [alpha, beta], albums: [alphaAlbum, betaAlbum])
        try await ingestTracks(ingester)
        XCTAssertEqual(try artistIds(storage), ["ar1", "ar2"])

        try await catalogSync(ingester, artists: [alpha], albums: [alphaAlbum])

        XCTAssertEqual(try artistIds(storage), ["ar1"])
    }

    /// A download outlives its album's removal, and its artist has to stay with it.
    func testKeepsTheArtistOfADownloadedSong() async throws {
        let storage = PersistentStorage(inMemory: true)
        let ingester = makeIngester(storage)
        try await catalogSync(ingester, artists: [alpha, beta], albums: [alphaAlbum, betaAlbum])
        try await ingestTracks(ingester)

        let context = ModelContext(storage.container)
        let song = try XCTUnwrap(context.fetch(FetchDescriptor<Song>()).first { $0.remoteId == "s2" })
        song.relFilePath = "Beta/Two.mp3"
        try context.save()

        try await catalogSync(ingester, artists: [alpha], albums: [alphaAlbum])

        XCTAssertEqual(try artistIds(storage), ["ar1", "ar2"])
    }

    /// A guest on a track needn't be in the server's artist list at all.
    func testKeepsAGuestArtistThatOnlyAppearsOnATrack() async throws {
        let storage = PersistentStorage(inMemory: true)
        let ingester = makeIngester(storage)
        try await catalogSync(ingester, artists: [alpha], albums: [alphaAlbum])
        try await ingester.ingest(songs: [
            IngestSong(
                id: "s3", title: "Duet", albumId: "al1", albumName: "First",
                artistId: "guest", artistName: "Guest",
                albumArtistId: "ar1", albumArtistName: "Alpha"
            ),
        ])

        try await catalogSync(ingester, artists: [alpha], albums: [alphaAlbum])

        XCTAssertEqual(try artistIds(storage), ["ar1", "guest"])
    }

    /// Credit-only artists come from the full song pass, which runs after the catalog
    /// prune and is skipped by a catalog refresh. The prune keeps them while they're
    /// credited; the next song pass that finds no credit removes them.
    func testCreditOnlyArtistStaysUntilItsCreditsAreGone() async throws {
        let storage = PersistentStorage(inMemory: true)
        let ingester = makeIngester(storage)
        try await catalogSync(ingester, artists: [alpha], albums: [alphaAlbum])

        let credited = [IngestSong(
            id: "s1", title: "One", albumId: "al1", albumName: "First", artistId: "ar1", artistName: "Alpha",
            participants: [
                "albumartist": [IngestParticipant(id: "ar1", name: "Alpha")],
                "composer": [IngestParticipant(id: "bach", name: "J.S. Bach")],
            ]
        )]
        try await ingester.ingest(songs: credited)
        var roles = ArtistRoleIndex()
        roles.add(credited)
        try await ingester.applyArtistRoles(roles)
        XCTAssertEqual(try artistIds(storage), ["ar1", "bach"])

        try await catalogSync(ingester, artists: [alpha], albums: [alphaAlbum])
        XCTAssertEqual(try artistIds(storage), ["ar1", "bach"], "catalog prune removed a credited artist")

        let uncredited = [IngestSong(
            id: "s1", title: "One", albumId: "al1", albumName: "First", artistId: "ar1", artistName: "Alpha",
            participants: ["albumartist": [IngestParticipant(id: "ar1", name: "Alpha")]]
        )]
        try await ingester.ingest(songs: uncredited)
        var retagged = ArtistRoleIndex()
        retagged.add(uncredited)
        try await ingester.applyArtistRoles(retagged)

        XCTAssertEqual(try artistIds(storage), ["ar1"])
    }
}
