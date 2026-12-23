import SwiftData
import XCTest
@testable import VerodromeKit

/// ReplayGain, sample rate and bit depth, from both Navidrome APIs down to what is stored,
/// played and shown.
final class AudioTagsTests: XCTestCase {
    // MARK: - Parsing

    func testSubsonicSongsCarryGainAndResolution() throws {
        let songs = try subsonicSongs("""
        <song id="s1" title="One" suffix="flac" samplingRate="96000" bitDepth="24">\
        <replayGain trackGain="-7.25" trackPeak="0.98" albumGain="-6.5" albumPeak="1"/></song>
        <song id="s2" title="Two" suffix="flac" samplingRate="44100" bitDepth="16">\
        <replayGain albumGain="3.5" albumPeak="0.5"/></song>
        <song id="s3" title="Three" suffix="m4a" samplingRate="44100" bitDepth="0"/>
        <song id="s4" title="Four" suffix="mp3"/>
        """)

        XCTAssertEqual(songs[0].replayGainDb, -7.25)
        XCTAssertEqual(songs[0].replayGainPeak, 0.98)
        XCTAssertEqual(songs[0].sampleRate, 96000)
        XCTAssertEqual(songs[0].bitDepth, 24)
        // No track gain, so the album's stands in, with its own peak.
        XCTAssertEqual(songs[1].replayGainDb, 3.5)
        XCTAssertEqual(songs[1].replayGainPeak, 0.5)
        XCTAssertNil(songs[2].bitDepth, "0 is how servers say there is none")
        XCTAssertNil(songs[3].replayGainDb)
        XCTAssertNil(songs[3].sampleRate)
    }

    func testNativeSongsCarryGainAndResolution() throws {
        let songs = try NavidromeNativeApi.songs(from: Data("""
        [{"id":"s1","title":"One","suffix":"flac","sampleRate":96000,"bitDepth":24,
          "rgTrackGain":-7.25,"rgTrackPeak":0.98,"rgAlbumGain":-6.5,"rgAlbumPeak":1},
         {"id":"s2","title":"Two","suffix":"m4a","sampleRate":44100,"bitDepth":0,
          "rgTrackGain":null,"rgTrackPeak":null,"rgAlbumGain":null,"rgAlbumPeak":null},
         {"id":"s3","title":"Three"}]
        """.utf8))

        XCTAssertEqual(songs[0].replayGainDb, -7.25)
        XCTAssertEqual(songs[0].replayGainPeak, 0.98)
        XCTAssertEqual(songs[0].sampleRate, 96000)
        XCTAssertEqual(songs[0].bitDepth, 24)
        XCTAssertNil(songs[1].replayGainDb)
        XCTAssertNil(songs[1].bitDepth)
        XCTAssertNil(songs[2].sampleRate)
    }

    // MARK: - Storage

    /// Some responses leave these out, and that must not erase what a full sync stored.
    func testStoredValuesSurviveAResponseWithoutThem() async throws {
        let storage = PersistentStorage(inMemory: true)
        let ingester = SwiftDataLibraryIngester(
            modelContainer: storage.container,
            accountInfo: AccountInfo(serverURL: "https://music.test", username: "vera"),
            apiType: .subsonic
        )
        try await ingester.ingest(songs: [IngestSong(
            id: "s1", title: "One",
            replayGain: ReplayGainTags(trackGain: -7.25, trackPeak: 0.98),
            sampleRate: 96000, bitDepth: 24
        )])
        try await ingester.ingest(songs: [IngestSong(id: "s1", title: "One")])

        let song = try XCTUnwrap(ModelContext(storage.container).fetch(FetchDescriptor<Song>()).first)
        XCTAssertEqual(song.replayGainDb, -7.25)
        XCTAssertEqual(song.replayGainPeak, 0.98)
        XCTAssertEqual(song.sampleRate, 96000)
        XCTAssertEqual(song.bitDepth, 24)
    }

    // MARK: - Playback gain

    func testCutsAreAppliedInFull() {
        XCTAssertEqual(ReplayGainTags.playbackGain(gain: -7.25, peak: 1), -7.25, accuracy: 0.001)
        XCTAssertEqual(ReplayGainTags.playbackGain(gain: -2, peak: 1.4), -2, accuracy: 0.001)
    }

    func testBoostStopsAtFullScale() {
        // A peak of 0.5 leaves about 6 dB before clipping.
        XCTAssertEqual(ReplayGainTags.playbackGain(gain: 3, peak: 0.5), 3, accuracy: 0.001)
        XCTAssertEqual(ReplayGainTags.playbackGain(gain: 9, peak: 0.5), 6.0206, accuracy: 0.001)
        XCTAssertEqual(ReplayGainTags.playbackGain(gain: 9, peak: 1), 0, accuracy: 0.001)
        XCTAssertEqual(ReplayGainTags.playbackGain(gain: 9, peak: 1.2), 0, accuracy: 0.001)
    }

    func testMissingOrBrokenValues() {
        XCTAssertEqual(ReplayGainTags.playbackGain(gain: nil, peak: 0.5), 0)
        XCTAssertEqual(ReplayGainTags.playbackGain(gain: .nan, peak: 0.5), 0)
        XCTAssertEqual(ReplayGainTags.playbackGain(gain: 4, peak: nil), 4)
        XCTAssertEqual(ReplayGainTags.playbackGain(gain: 4, peak: 0), 4)
    }

    // MARK: - Quality label

    func testResolutionLabel() {
        XCTAssertEqual(AudioResolution.label(contentType: "flac", sampleRate: 96000, bitDepth: 24), "96/24")
        XCTAssertEqual(AudioResolution.label(contentType: "audio/flac", sampleRate: 44100, bitDepth: 16), "44.1/16")
        XCTAssertEqual(AudioResolution.label(contentType: "wav", sampleRate: 176400, bitDepth: 24), "176.4/24")
    }

    func testNoResolutionLabelForLossyOrIncompleteSongs() {
        XCTAssertNil(AudioResolution.label(contentType: "mp3", sampleRate: 44100, bitDepth: 16))
        XCTAssertNil(AudioResolution.label(contentType: "m4a", sampleRate: 44100, bitDepth: 16))
        XCTAssertNil(AudioResolution.label(contentType: "flac", sampleRate: 96000, bitDepth: nil))
        XCTAssertNil(AudioResolution.label(contentType: "flac", sampleRate: nil, bitDepth: 24))
        XCTAssertNil(AudioResolution.label(contentType: "dsf", sampleRate: 2_822_400, bitDepth: 1))
        XCTAssertNil(AudioResolution.label(contentType: nil, sampleRate: 96000, bitDepth: 24))
    }

    // MARK: - Lyric offset

    /// OpenSubsonic: a positive offset makes the lyrics appear sooner.
    func testStructuredLyricsOffsetDirection() throws {
        XCTAssertEqual(try lyrics(offset: 500), "[00:00.00]First\n[00:09.50]Second")
        XCTAssertEqual(try lyrics(offset: -500), "[00:00.70]First\n[00:10.50]Second")
    }

    // MARK: - Helpers

    private func response(_ body: String) -> Data {
        Data(#"<subsonic-response xmlns="http://subsonic.org/restapi" status="ok" version="1.16.1">\#(body)</subsonic-response>"#.utf8)
    }

    private func subsonicSongs(_ songs: String) throws -> [IngestSong] {
        try SubsonicParsers.parseSongList(data: response("<randomSongs>\(songs)</randomSongs>"))
    }

    private func lyrics(offset: Int) throws -> String? {
        try SubsonicParsers.parseLyrics(data: response("""
        <lyricsList><structuredLyrics lang="eng" synced="true" offset="\(offset)">\
        <line start="200">First</line><line start="10000">Second</line></structuredLyrics></lyricsList>
        """))
    }
}
