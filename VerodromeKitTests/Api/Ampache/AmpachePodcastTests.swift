import SwiftData
import XCTest
@testable import VerodromeKit

/// Podcast episodes, which Ampache numbers from 1 just like songs.
final class AmpachePodcastTests: XCTestCase {
    private var version = "8.5.0"
    private var answers: [String: String] = [:]
    private var requests: [[String: String]] = []

    override func setUp() {
        super.setUp()
        StubURLProtocol.handler = { [unowned self] request in
            let items = URLComponents(url: request.url!, resolvingAgainstBaseURL: false)?.queryItems ?? []
            let query = Dictionary(items.map { ($0.name, $0.value ?? "") }) { $1 }
            requests.append(query)
            let body = query["action"] == "handshake"
                ? "<auth>token</auth><api>\(version)</api>"
                : answers[query["action"] ?? ""] ?? "<success code=\"1\">ok</success>"
            let response = HTTPURLResponse(url: request.url!, statusCode: 200, httpVersion: nil, headerFields: nil)!
            return (response, Data("<root>\(body)</root>".utf8))
        }
    }

    override func tearDown() {
        StubURLProtocol.handler = nil
        super.tearDown()
    }

    // MARK: - Ids

    func testAnEpisodeAndASongOfTheSameNumberAreToldApart() {
        let restore = ScopedID.override(untagged: "first", accounts: ["first", "second"])
        defer { restore() }
        for account in ["first", "second"] {
            let song = ScopedID.make("12", account: account)
            let episode = ScopedID.makeEpisode("12", account: account)
            XCTAssertNotEqual(song, episode)
            XCTAssertNil(ScopedID.episodeId(of: song))
            XCTAssertEqual(ScopedID.episodeId(of: episode), "12")
            XCTAssertEqual(ScopedID.accountKey(of: episode), account)
            // Where a song is expected, an episode must not pass for one.
            XCTAssertNil(Int(ScopedID.remoteId(of: episode).prefix(1)))
            XCTAssertEqual(ScopedID.episodeId(of: ScopedID.remoteId(of: episode)), "12")
            XCTAssertEqual(ScopedID.adopt(episode, account: account), episode)
        }
        XCTAssertEqual(ScopedID.adopt("episode~12", account: "second"), ScopedID.makeEpisode("12", account: "second"))
    }

    func testQueuesStoredBeforeStillPlayTheirEpisodes() throws {
        let stored = #"[{"playableId":"12","kind":"podcastEpisode","title":"E"},{"playableId":"12","kind":"song","title":"S"}]"#
        let items = try JSONDecoder().decode([QueueItem].self, from: Data(stored.utf8))
        XCTAssertEqual(items.map(\.playableId), ["episode~12", "12"])
        let again = try JSONDecoder().decode([QueueItem].self, from: JSONEncoder().encode(items))
        XCTAssertEqual(again.map(\.playableId), ["episode~12", "12"])
    }

    // MARK: - Addresses

    func testEpisodesAreAskedForAsEpisodesAndAsTheyAre() async throws {
        for (server, action) in [("6.6.1", "stream"), ("850000", "download")] {
            version = server
            let api = AmpacheApi(configuration: configuration)
            _ = try await api.login(credentials: credentials)
            let provider = BackendURLProvider { _, _ in api }
            for (format, bitrate) in [(StreamFormat.original, nil), (.mp3, 192), (.aac, 256)] as [(StreamFormat, Int?)] {
                let stream = try await query(provider.streamURL(forPlayableId: "episode~12", maxBitrate: bitrate, format: format))
                XCTAssertEqual(stream["type"], "podcast_episode")
                XCTAssertEqual(stream["id"], "12")
                XCTAssertEqual(stream["action"], action, server)
                XCTAssertNil(stream["bitrate"])
                let download = try await query(provider.downloadURL(forPlayableId: "episode~12", maxBitrate: bitrate, format: format))
                XCTAssertEqual(download["type"], "podcast_episode")
                XCTAssertEqual(download["id"], "12")
                XCTAssertEqual(download["format"], "raw")
                XCTAssertNil(download["bitrate"])
            }
            let song = try await query(provider.streamURL(forPlayableId: "12", maxBitrate: 192, format: .mp3))
            XCTAssertEqual(song["type"], "song")
            XCTAssertEqual(song["format"], "mp3")
        }
    }

    // MARK: - Plays

    func testAnEpisodeDoesNotCountAsAPlayOfASong() async throws {
        let (syncer, _) = try await makeSyncer()
        try await syncer.scrobble(playableId: "episode~12", timestamp: .now, duration: 60)
        XCTAssertFalse(requests.contains { $0["action"] == "record_play" })
        try await syncer.scrobble(playableId: "12", timestamp: .now, duration: 60)
        XCTAssertEqual(requests.last { $0["action"] == "record_play" }?["id"], "12")
    }

    // MARK: - Library

    func testOnlyEpisodesTheServerHasAreListed() async throws {
        let (syncer, storage) = try await makeSyncer()
        func stored() throws -> (podcast: Podcast, episodes: [String]) {
            let repository = LibraryRepository(context: ModelContext(storage.container))
            let podcasts = try repository.context.fetch(FetchDescriptor<Podcast>())
            XCTAssertEqual(podcasts.count, 1)
            let podcast = try XCTUnwrap(podcasts.first)
            return (podcast, try repository.episodes(of: podcast).map(\.title))
        }
        answers["podcast"] = podcast([(3, "Newest", nil), (2, "Second", "audio/mpeg"), (1, "First", "audio/mp4")])
        try await syncer.sync(podcastId: "1")
        XCTAssertEqual(try stored().episodes, ["Second", "First"])
        XCTAssertEqual(try stored().podcast.episodeCount, 2)
        // The podcast is named again inside every episode, without these.
        XCTAssertEqual(try stored().podcast.title, "Talk")
        XCTAssertEqual(try stored().podcast.descriptionText, "About things")

        // One arrives on the server, another one is cleared from it, and comes back.
        answers["podcast"] = podcast([(3, "Newest", "audio/mpeg"), (2, "Second", "audio/mpeg"), (1, "First", nil)])
        try await syncer.sync(podcastId: "1")
        XCTAssertEqual(try stored().episodes, ["Newest", "Second"])
        XCTAssertEqual(try stored().podcast.episodeCount, 2)
        answers["podcast"] = podcast([(1, "First", "audio/mpeg")])
        try await syncer.sync(podcastId: "1")
        XCTAssertEqual(try stored().episodes, ["First"])
        answers["podcast"] = podcast([])
        try await syncer.sync(podcastId: "1")
        XCTAssertEqual(try stored().episodes, [])
    }

    // MARK: - Helpers

    /// As Ampache 8.5 sends it, shortened.
    private func podcast(_ episodes: [(id: Int, title: String, type: String?)]) -> String {
        let rows = episodes.map {
            """
            <podcast_episode id="\($0.id)"><title><![CDATA[\($0.title)]]></title><podcast id="1"><name><![CDATA[Talk]]></name></podcast>\
            <pubdate><![CDATA[2026-12-0\($0.id)T10:00:00+00:00]]></pubdate><mime><![CDATA[\($0.type ?? "")]]></mime><time>70</time></podcast_episode>
            """
        }
        return "<total_count>0</total_count><podcast id=\"1\"><name>Talk</name><description>About things</description>\(rows.joined())</podcast>"
    }

    private func query(_ url: URL) -> [String: String] {
        let items = URLComponents(url: url, resolvingAgainstBaseURL: false)?.queryItems ?? []
        return Dictionary(items.map { ($0.name, $0.value ?? "") }) { $1 }
    }

    private var configuration: URLSessionConfiguration {
        let configuration = URLSessionConfiguration.ephemeral
        configuration.protocolClasses = [StubURLProtocol.self]
        return configuration
    }

    private var credentials: LoginCredentials {
        LoginCredentials(serverURL: URL(string: "https://music.test")!, username: "vera", password: "pw")
    }

    private func makeSyncer() async throws -> (AmpacheLibrarySyncer, PersistentStorage) {
        let server = AmpacheServerApi(configuration: configuration)
        server.configure(credentials: credentials)
        _ = try await server.handshake()
        let storage = PersistentStorage(inMemory: true)
        let ingester = SwiftDataLibraryIngester(
            modelContainer: storage.container,
            accountInfo: AccountInfo(serverURL: "https://music.test", username: "vera"),
            apiType: .ampache
        )
        return (AmpacheLibrarySyncer(server: server, ingestor: ingester), storage)
    }
}
