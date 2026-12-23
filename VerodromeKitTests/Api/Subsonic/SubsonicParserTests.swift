import XCTest
@testable import VerodromeKit

final class SubsonicParserTests: XCTestCase {
    func testArtistParser() throws {
        let data = try fixture("subsonic_artists.xml")
        let artists = try SubsonicParsers.parseArtists(data: data)
        XCTAssertEqual(artists.count, 2)
        XCTAssertEqual(artists.first?.name, "Alpha")
        XCTAssertEqual(artists[0].albumCount, 2)
        XCTAssertEqual(artists[0].songCount, 24)
        XCTAssertEqual(artists[1].albumCount, 1)
        XCTAssertNil(artists[1].songCount)
    }

    /// The artist index only marks starred artists, so a missing `starred` there must
    /// stay nil instead of wiping a local like; getArtist is authoritative and reads it
    /// as unstarred.
    func testArtistParserReadsStarredAndRating() throws {
        let data = try fixture("subsonic_artists.xml")
        let index = try SubsonicParsers.parseArtists(data: data)
        XCTAssertEqual(index[0].isFavorite, true)
        XCTAssertEqual(index[0].rating, 4)
        XCTAssertNil(index[1].isFavorite)
        XCTAssertNil(index[1].rating)

        let detail = try SubsonicParsers.parseArtists(data: data, favoriteAbsentMeans: false)
        XCTAssertEqual(detail[0].isFavorite, true)
        XCTAssertEqual(detail[1].isFavorite, false)
    }

    func testGenreParser() throws {
        let data = try fixture("subsonic_genres.xml")
        let genres = try SubsonicParsers.parseGenres(data: data)
        XCTAssertEqual(genres.count, 2)
        XCTAssertEqual(genres[0].name, "Electronic")
        XCTAssertEqual(genres[0].albumCount, 2)
        XCTAssertEqual(genres[0].songCount, 12)
        XCTAssertEqual(genres[1].name, "Ambient")
        XCTAssertEqual(genres[1].albumCount, 1)
        XCTAssertEqual(genres[1].songCount, 4)
    }

    /// Subsonic proper says nothing about smart playlists, so the OpenSubsonic `readonly`
    /// and `validUntil` attributes are the only way to keep them out of the add-to-playlist
    /// list before the server rejects the attempt. `readonly` also covers playlists someone
    /// else owns, which is why it is tracked separately from smartness.
    func testPlaylistParserReadsReadonlyAndValidUntil() throws {
        let data = try fixture("subsonic_playlists.xml")
        let playlists = try SubsonicParsers.parsePlaylists(data: data)
        XCTAssertEqual(playlists.count, 3)

        XCTAssertEqual(playlists[0].name, "Road Trip")
        XCTAssertEqual(playlists[0].songCount, 24)
        XCTAssertFalse(playlists[0].isReadOnly)
        XCTAssertFalse(playlists[0].isSmart)

        // A regenerating list: readonly, and dated by when the server will rebuild it.
        XCTAssertTrue(playlists[1].isReadOnly)
        XCTAssertTrue(playlists[1].isSmart)

        // Someone else's ordinary playlist: readonly, but not smart.
        XCTAssertTrue(playlists[2].isReadOnly)
        XCTAssertFalse(playlists[2].isSmart)
        XCTAssertEqual(playlists[2].owner, "someone_else")
    }

    /// Plays and rating drive the Songs and Albums sort options, so they have to survive
    /// parsing. Absent values must stay nil rather than becoming 0, or a response
    /// without them wipes what an earlier sync stored.
    func testAlbumDetailParserReadsPlayCountAndRating() throws {
        let data = try fixture("subsonic_album_detail.xml")
        let (albums, songs) = try SubsonicParsers.parseAlbumDetail(data: data)
        XCTAssertEqual(albums.first?.rating, 5)
        XCTAssertEqual(songs.count, 3)
        XCTAssertEqual(songs[0].playCount, 17)
        XCTAssertEqual(songs[0].rating, 4)
        XCTAssertNil(songs[1].playCount)
        XCTAssertNil(songs[1].rating)
        // Most servers send "3", a few send "3.0", which `Int(_:)` alone rejects.
        XCTAssertEqual(songs[2].rating, 3)
    }

    /// `getRandomSongs` returns a flat list under its own element, and unlike album
    /// detail there is no parent node to fall back on — every song states its own album.
    func testSongListParserReadsFlatRandomSongs() throws {
        let songs = try SubsonicParsers.parseSongList(data: fixture("subsonic_random_songs.xml"))
        XCTAssertEqual(songs.map(\.id), ["331", "412", "507"])
        XCTAssertEqual(songs.map(\.albumId), ["55", "56", "57"])
        XCTAssertEqual(songs.map(\.artId), ["al-55", "al-56", "al-57"])
        XCTAssertEqual(songs[0].artistName, "Portico")
        XCTAssertEqual(songs[0].playCount, 17)
        XCTAssertNil(songs[1].playCount)
        XCTAssertEqual(songs[2].rating, 3)
    }

    /// `getSimilarSongs` nests songs under `similarSongs`; the same flat song parser applies.
    func testSongListParserReadsSimilarSongs() throws {
        let songs = try SubsonicParsers.parseSongList(data: fixture("subsonic_similar_songs.xml"))
        XCTAssertEqual(songs.map(\.id), ["331", "412", "507"])
        XCTAssertEqual(songs[0].title, "Blue Line")
        XCTAssertEqual(songs[1].albumId, "56")
        XCTAssertEqual(songs[2].artistName, "Beta")
    }

    /// `getTopSongs` nests songs under `topSongs`; the same flat song parser applies.
    func testSongListParserReadsTopSongs() throws {
        let songs = try SubsonicParsers.parseSongList(data: fixture("subsonic_top_songs.xml"))
        XCTAssertEqual(songs.map(\.id), ["331", "412", "507"])
        XCTAssertEqual(songs[0].title, "Blue Line")
        XCTAssertEqual(songs[1].albumId, "56")
        XCTAssertEqual(songs[2].artistName, "Beta")
    }

    /// Songs nested in an album detail response leave off what the parent already says,
    /// so they have to inherit the album's id and cover art rather than come back bare.
    func testAlbumDetailSongsInheritTheAlbum() throws {
        let (_, songs) = try SubsonicParsers.parseAlbumDetail(data: fixture("subsonic_album_detail.xml"))
        XCTAssertTrue(songs.allSatisfy { $0.albumId == "55" })
        XCTAssertTrue(songs.allSatisfy { $0.albumName == "Living Fields" })
        XCTAssertTrue(songs.allSatisfy { $0.artId == "al-55" })
    }

    func testPingStatus() throws {
        let data = try fixture("subsonic_ping.xml")
        XCTAssertNoThrow(try SubsonicParsers.checkForError(data: data))
        let info = try SubsonicParsers.parseServerInfo(data: data)
        XCTAssertFalse(info.version.isEmpty)
    }

    func testLyricsParser() throws {
        let data = try fixture("subsonic_lyrics.xml")
        let lyrics = try SubsonicParsers.parseLyrics(data: data)
        XCTAssertEqual(lyrics, "Line one of the song\nLine two of the song")
    }

    func testStructuredLyricsParserEmitsLrcTimestamps() throws {
        let data = try fixture("subsonic_synced_lyrics.xml")
        let lyrics = try SubsonicParsers.parseLyrics(data: data)
        XCTAssertEqual(lyrics, "[00:00.00]First line\n[00:12.34]Second line\n[01:05.50]Third line")
    }

    private func enhancedLyrics(_ structured: String) throws -> String? {
        let xml = #"<subsonic-response status="ok" version="1.16.1"><lyricsList>\#(structured)</lyricsList></subsonic-response>"#
        return try SubsonicParsers.parseLyrics(data: Data(xml.utf8))
    }

    /// The example from the OpenSubsonic docs: positions are bytes, and the space between
    /// two words is a cue of its own.
    func testWordTimingsBecomeWordTags() throws {
        let lyrics = try enhancedLyrics("""
        <structuredLyrics kind="main" lang="ko" synced="true">
          <line start="2747" end="4500">눈을 뜬</line><line start="6214">plain</line>
          <cueLine index="0" start="2747" end="4500" value="눈을 뜬">
            <cue start="2747" end="3018" byteStart="0" byteEnd="2">눈</cue>
            <cue start="3018" end="3179" byteStart="3" byteEnd="5">을</cue>
            <cue start="3179" end="3582" byteStart="6" byteEnd="6"> </cue>
            <cue start="3582" end="4100" byteStart="7" byteEnd="9">뜬</cue>
          </cueLine>
        </structuredLyrics>
        <structuredLyrics kind="translation" lang="eng" synced="true"><line start="2747">I opened</line></structuredLyrics>
        """)
        XCTAssertEqual(lyrics, "[00:02.74]<00:02.74>눈<00:03.01>을<00:03.17> <00:03.58>뜬<00:04.10>\n[00:06.21]plain")
    }

    func testPausesUntimedTextAndTheOffsetSurvive() throws {
        let lyrics = try enhancedLyrics("""
        <structuredLyrics synced="true" offset="100"><line start="1000">Oh love love me</line>
        <cueLine index="0" start="1000" value="Oh love love me">
          <cue start="1000" end="1300" byteStart="0" byteEnd="1">Oh</cue>
          <cue start="1900" end="2300" byteStart="8" byteEnd="11">love</cue>
          <cue start="2300" end="2600" byteStart="13" byteEnd="14">me</cue>
        </cueLine></structuredLyrics>
        """)
        XCTAssertEqual(lyrics, "[00:00.90]<00:00.90>Oh<00:01.20> love <00:01.80>love<00:02.20> <00:02.20>me<00:02.50>")
        XCTAssertEqual(LyricsParser.parse(lyrics ?? "").first?.text, "Oh love love me")
    }

    func testBackingVocalsFollowTheLead() throws {
        let lyrics = try enhancedLyrics("""
        <structuredLyrics kind="main" synced="true"><line start="1000">Hello echo</line>
        <agent id="lead" role="main"/><agent id="backing" role="bg"/>
        <cueLine index="0" agentId="lead" start="1000" value="Hello"><cue start="1000" end="2800" byteStart="0" byteEnd="4">Hello</cue></cueLine>
        <cueLine index="0" agentId="backing" start="1000" value="echo"><cue start="2000" end="2500" byteStart="0" byteEnd="3">echo</cue></cueLine>
        </structuredLyrics>
        """)
        let line = try XCTUnwrap(LyricsParser.parse(lyrics ?? "").first)
        XCTAssertEqual(line.text, "Hello echo")
        XCTAssertEqual(line.words.first, LyricWord(text: "Hello", start: 1, end: 2.8))
        XCTAssertEqual(line.words.last, LyricWord(text: "echo", start: 2, end: 2.5))
    }

    /// Positions outside the text, or halfway through a character, leave the plain line.
    func testTimingsThatDoNotFitTheTextAreDropped() throws {
        for (first, last) in [(0, 99), (4, 2), (0, 0)] {
            let lyrics = try enhancedLyrics("""
            <structuredLyrics synced="true"><line start="1000">눈을</line><cueLine index="0" value="눈을">
            <cue start="1000" byteStart="\(first)" byteEnd="\(last)">x</cue></cueLine></structuredLyrics>
            """)
            XCTAssertEqual(lyrics, "[00:01.00]눈을")
        }
    }

    func testMusicDirectoryParser() throws {
        let data = try fixture("subsonic_music_directory.xml")
        let entries = try SubsonicParsers.parseMusicDirectory(data: data)
        XCTAssertEqual(entries.count, 2)
        XCTAssertEqual(entries[0].kind, .folder)
        XCTAssertEqual(entries[1].kind, .song)
        XCTAssertEqual(entries[1].duration, 240)
        XCTAssertEqual(entries[1].artistName, "Alpha")
    }

    func testStarred2ParserReadsAlbumsAndSongs() throws {
        let data = try fixture("subsonic_starred2.xml")
        let albums = try SubsonicParsers.parseStarredAlbums(data: data)
        let songs = try SubsonicParsers.parseStarredSongs(data: data)
        XCTAssertEqual(albums.map(\.id), ["al1"])
        XCTAssertEqual(songs.map(\.id), ["s1", "s2"])
        XCTAssertEqual(songs[0].title, "Still Starred")
    }

    func testGetSongParserReadsStarredAndRating() throws {
        let liked = try XCTUnwrap(SubsonicParsers.parseSong(data: fixture("subsonic_song_starred.xml")))
        XCTAssertEqual(liked.isFavorite, true)
        XCTAssertEqual(liked.rating, 5)

        let unliked = try XCTUnwrap(SubsonicParsers.parseSong(data: fixture("subsonic_song_unstarred.xml")))
        XCTAssertEqual(unliked.isFavorite, false)
        XCTAssertEqual(unliked.rating, 0)
    }

    /// The server type decides whether the track sync can use Navidrome's bulk endpoint
    /// instead of crawling every album, and it arrives as a root attribute — a ping
    /// response has no child elements to read it from.
    func testServerInfoParserReadsRootAttributes() throws {
        let navidrome = try SubsonicParsers.parseServerInfo(data: fixture("subsonic_ping_navidrome.xml"))
        XCTAssertEqual(navidrome.name, "navidrome")
        XCTAssertEqual(navidrome.version, "0.61.2 (aa84e645)")
        XCTAssertEqual(navidrome.apiVersion, "1.16.1")
    }

    /// The ping a Navidrome 0.65.0 release build sends. The version string feeds the
    /// canonical-ID gate, so it has to come through with its build hash intact.
    func testServerInfoParserReadsNavidrome065Ping() throws {
        let xml = """
        <?xml version="1.0" encoding="UTF-8"?>
        <subsonic-response xmlns="http://subsonic.org/restapi" status="ok" version="1.16.1" type="navidrome" serverVersion="0.65.0 (7a1c3e9d)" openSubsonic="true"/>
        """
        let info = try SubsonicParsers.parseServerInfo(data: Data(xml.utf8))
        XCTAssertEqual(info.name, "navidrome")
        XCTAssertEqual(info.version, "0.65.0 (7a1c3e9d)")
        XCTAssertEqual(info.apiVersion, "1.16.1")
        XCTAssertEqual(NavidromeVersion.epoch(of: info.version), 1)
    }

    /// Servers that report no type at all still have to parse.
    func testServerInfoParserFallsBackWithoutAType() throws {
        let plain = try SubsonicParsers.parseServerInfo(data: fixture("subsonic_ping.xml"))
        XCTAssertEqual(plain.name, "Subsonic")
        XCTAssertEqual(plain.version, "1.16.1")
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
