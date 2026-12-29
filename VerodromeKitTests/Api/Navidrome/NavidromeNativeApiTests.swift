import XCTest
@testable import VerodromeKit

final class NavidromeNativeApiTests: XCTestCase {
    func testSongDecodingMapsOntoIngestSong() throws {
        let data = try fixture("navidrome_songs.json")
        let songs = try NavidromeNativeApi.songs(from: data)

        XCTAssertEqual(songs.count, 2)

        let first = songs[0]
        XCTAssertEqual(first.id, "mf-1")
        XCTAssertEqual(first.title, "Opening")
        XCTAssertEqual(first.albumId, "al-1")
        XCTAssertEqual(first.albumName, "First Light")
        XCTAssertEqual(first.artistId, "ar-1")
        XCTAssertEqual(first.artistName, "Alpha")
        XCTAssertEqual(first.trackNumber, 1)
        XCTAssertEqual(first.discNumber, 1)
        XCTAssertEqual(first.duration ?? 0, 245.32, accuracy: 0.001)
        XCTAssertEqual(first.bitrate, 320)
        XCTAssertEqual(first.format, "mp3")
        XCTAssertEqual(first.playCount, 17)
        XCTAssertEqual(first.rating, 4)
    }

    /// Navidrome omits zero-valued annotations entirely, so a song nobody has played has
    /// no `playCount` key. That has to arrive as nil, not 0, or a bulk sync would erase a
    /// play this device scrobbled before the server accepted it.
    func testAbsentAnnotationsStayNil() throws {
        let data = try fixture("navidrome_songs.json")
        let songs = try NavidromeNativeApi.songs(from: data)

        XCTAssertNil(songs[1].playCount)
        XCTAssertNil(songs[1].rating)
    }

    /// Only id and title are guaranteed; a row missing everything else still has to map.
    func testSparseRowDecodes() throws {
        let songs = try NavidromeNativeApi.songs(from: Data(#"[{"id": "mf-3", "title": "Untitled"}]"#.utf8))

        let sparse = songs[0]
        XCTAssertEqual(sparse.id, "mf-3")
        XCTAssertEqual(sparse.title, "Untitled")
        XCTAssertNil(sparse.albumId)
        XCTAssertNil(sparse.artistId)
        XCTAssertNil(sparse.bitrate)
    }

    /// Navidrome goes on listing songs whose file is gone, and counting them.
    func testMissingSongsAreLeftOutButCounted() throws {
        let page = try NavidromeNativeApi.page(from: fixture("navidrome_songs.json"), total: 3)
        XCTAssertEqual(page.songs.map(\.id), ["mf-1", "mf-2"])
        XCTAssertEqual(page.rowIds, ["mf-1", "mf-2", "mf-3"])
        XCTAssertEqual(page.total, 3)
    }

    /// Cover art is left unset so the ingester keeps what the catalog sync stored rather
    /// than overwriting it with a guess.
    func testCoverArtIsLeftToTheCatalog() throws {
        let data = try fixture("navidrome_songs.json")
        let songs = try NavidromeNativeApi.songs(from: data)

        XCTAssertTrue(songs.allSatisfy { $0.artId == nil })
    }

    /// A `/api/song` row as Navidrome 0.65 sends it, including `addedAt` (new in 0.65),
    /// `birthTime` and `participants`. Fields the app doesn't map must be ignored.
    func testNavidrome065SongRowDecodes() throws {
        let json = """
        [{
          "id": "5cLJPkLA5DK2BADhoeotPk", "libraryId": 1, "libraryName": "Music",
          "folderId": "3Qk1yWzN8hS0mBv2Lr7xTd", "path": "Alpha/First Light/01 Opening.flac",
          "title": "Opening", "album": "First Light", "albumId": "1nD8sGq2LwYp4XvB7cK0Rm",
          "artist": "Alpha", "artistId": "6hT2pLr9VxQ1mZc4Bn8sKe",
          "albumArtist": "Alpha", "albumArtistId": "6hT2pLr9VxQ1mZc4Bn8sKe",
          "participants": {"artist": [{"id": "6hT2pLr9VxQ1mZc4Bn8sKe", "name": "Alpha"}]},
          "trackNumber": 1, "discNumber": 1, "year": 2019, "size": 31457280,
          "suffix": "flac", "duration": 245.32, "bitRate": 1024, "sampleRate": 44100,
          "bitDepth": 16, "channels": 2, "hasCoverArt": true, "missing": false,
          "tags": {"genre": ["Ambient"]},
          "birthTime": "2019-04-02T10:00:00Z", "createdAt": "2026-11-29T21:40:00Z",
          "updatedAt": "2026-11-29T21:40:00Z", "addedAt": "2026-11-29T21:40:00Z",
          "playCount": 3, "playDate": "2026-11-28T08:00:00Z", "rating": 5, "starred": true
        }]
        """
        let songs = try NavidromeNativeApi.songs(from: Data(json.utf8))

        XCTAssertEqual(songs.count, 1)
        let song = songs[0]
        XCTAssertEqual(song.id, "5cLJPkLA5DK2BADhoeotPk")
        XCTAssertEqual(song.title, "Opening")
        XCTAssertEqual(song.albumId, "1nD8sGq2LwYp4XvB7cK0Rm")
        XCTAssertEqual(song.artistId, "6hT2pLr9VxQ1mZc4Bn8sKe")
        XCTAssertEqual(song.bitrate, 1024)
        XCTAssertEqual(song.format, "flac")
        XCTAssertEqual(song.playCount, 3)
        XCTAssertEqual(song.rating, 5)
    }

    /// A `/api/share` row as Navidrome 0.65 sends it, with the columns the app ignores.
    func testNavidrome065ShareRowDecodes() throws {
        let json = """
        [{
          "id": "ab12cd", "userId": "u1", "username": "listener", "description": "Living Fields",
          "downloadable": true, "expiresAt": "2026-12-31T10:15:00.5Z",
          "lastVisitedAt": "2026-11-29T21:00:00Z", "resourceIds": "1nD8sGq2LwYp4XvB7cK0Rm",
          "resourceType": "album", "contents": "Living Fields", "format": "", "maxBitRate": 0,
          "visitCount": 4, "createdAt": "2026-11-01T09:00:00Z", "updatedAt": "2026-11-01T09:00:00Z",
          "url": "https://music.example/share/ab12cd", "imageUrl": "https://music.example/share/img/x"
        }]
        """
        let rows = try NavidromeNativeApi.shares(from: Data(json.utf8))

        XCTAssertEqual(rows.count, 1)
        XCTAssertEqual(rows[0].id, "ab12cd")
        XCTAssertTrue(rows[0].downloadable)
        XCTAssertEqual(rows[0].shareResourceType, .album)
        XCTAssertNotNil(rows[0].expiresAt)
    }

    func testMalformedPayloadThrows() {
        let data = Data(#"{"songs": []}"#.utf8)
        XCTAssertThrowsError(try NavidromeNativeApi.songs(from: data))
    }

    private func fixture(_ name: String) throws -> Data {
        let path = URL(fileURLWithPath: #filePath)
            .deletingLastPathComponent()
            .deletingLastPathComponent()
            .deletingLastPathComponent()
            .appendingPathComponent("Fixtures")
            .appendingPathComponent(name)
        return try Data(contentsOf: path)
    }
}
