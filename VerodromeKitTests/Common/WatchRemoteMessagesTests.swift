import XCTest

/// `Shared/WatchRemoteMessages.swift` is compiled into this target as well as the two
/// apps, so these check the exact encoding the phone and the watch exchange.
final class WatchRemoteMessagesTests: XCTestCase {
    private let album = WatchItem(kind: .album, remoteId: "acct|al-1", title: "Blue", subtitle: "Joni Mitchell")
    private let song = WatchItem(kind: .song, remoteId: "acct|so-9", title: "River", subtitle: nil)

    func testEveryRequestSurvivesTheTrip() throws {
        let requests: [WatchRequest] = [
            .list(.recentlyPlayed),
            .list(.favorites),
            .play(album, list: .recentlyAdded),
            .play(song, list: .favorites),
            .shuffleAll,
            .toggleFavorite,
            .nowPlaying,
        ]
        for request in requests {
            let data = try WatchRemote.encode(WatchRequestEnvelope(request))
            let decoded = try WatchRemote.decode(WatchRequestEnvelope.self, from: data)
            XCTAssertEqual(decoded.request, request)
            XCTAssertEqual(decoded.version, WatchRemote.protocolVersion)
        }
    }

    func testResponsesSurviveTheTrip() throws {
        let state = WatchNowPlaying(
            itemId: "so-9|song",
            title: "River",
            artist: "Joni Mitchell",
            album: "Blue",
            isPlaying: true,
            canFavorite: true,
            isFavorite: false,
            artwork: Data([0xFF, 0xD8, 0xFF])
        )

        let items = try roundTrip(.items([album, song]))
        guard case .items(let decodedItems) = items else { return XCTFail("expected items, got \(items)") }
        XCTAssertEqual(decodedItems, [album, song])

        let playing = try roundTrip(.nowPlaying(state))
        guard case .nowPlaying(let decodedState) = playing else { return XCTFail("expected now playing") }
        XCTAssertEqual(decodedState, state)

        let idle = try roundTrip(.nowPlaying(nil))
        guard case .nowPlaying(let none) = idle else { return XCTFail("expected now playing") }
        XCTAssertNil(none)

        let failed = try roundTrip(.failed(.notSignedIn))
        guard case .failed(let failure) = failed else { return XCTFail("expected failure") }
        XCTAssertEqual(failure, .notSignedIn)

        guard case .started = try roundTrip(.started) else { return XCTFail("expected started") }
    }

    /// Rows are told apart by kind as well as id: an album and a playlist can share one.
    func testItemIdentityIncludesKind() {
        let playlist = WatchItem(kind: .playlist, remoteId: album.remoteId, title: "Blue", subtitle: nil)
        XCTAssertNotEqual(playlist.id, album.id)
    }

    func testEveryFailureHasAMessage() {
        let failures: [WatchFailure] = [
            .notSignedIn, .notFound, .nothingPlaying, .cannotFavorite,
            .unsupportedVersion, .phoneUnreachable, .unavailable,
        ]
        for failure in failures {
            XCTAssertFalse(failure.message.isEmpty, "\(failure)")
        }
    }

    private func roundTrip(_ response: WatchResponse) throws -> WatchResponse {
        try WatchRemote.decode(WatchResponse.self, from: WatchRemote.encode(response))
    }
}
