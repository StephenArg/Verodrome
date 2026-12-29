import SwiftData
import XCTest
@testable import VerodromeKit

/// The order albums play in, and finding things by the name someone says or types.
@MainActor
final class AlbumOrderAndNameTests: XCTestCase {
    private var storage: PersistentStorage!

    override func tearDown() {
        storage = nil
        super.tearDown()
    }

    func testAlbumsPlayFromTheFirstDiscToTheLast() throws {
        let (context, account) = try makeLibrary()
        let album = Album(remoteId: "al", title: "Double", account: account)
        context.insert(album)
        for (disc, track) in [(2, 1), (1, 2), (nil, 1), (2, 2), (1, 3)] as [(Int?, Int)] {
            let song = Song(remoteId: "\(disc ?? 0)-\(track)", title: "T\(track)", account: account)
            song.disc = disc
            song.track = track
            song.album = album
            context.insert(song)
        }
        try context.save()

        XCTAssertEqual(album.songs.inAlbumOrder().map(\.remoteId), ["0-1", "1-2", "1-3", "2-1", "2-2"])
        let discs = album.songs.byDisc()
        XCTAssertEqual(discs.map(\.number), [1, 2])
        XCTAssertEqual(discs.map { $0.songs.map(\.remoteId) }, [["0-1", "1-2", "1-3"], ["2-1", "2-2"]])
        XCTAssertTrue(discs.showsDiscs)
    }

    func testOneDiscShowsNoHeadingUnlessItIsALaterOne() throws {
        let (context, account) = try makeLibrary()
        let songs = [1, 2].map { track -> Song in
            let song = Song(remoteId: "\(track)", title: "T", account: account)
            song.track = track
            context.insert(song)
            return song
        }
        XCTAssertFalse(songs.byDisc().showsDiscs)
        XCTAssertFalse([Song]().byDisc().showsDiscs)
        songs.forEach { $0.disc = 2 }
        XCTAssertTrue(songs.byDisc().showsDiscs)
    }

    func testExactNamesWinOverNamesThatContainThem() throws {
        let (context, account) = try makeLibrary()
        context.insert(Album(remoteId: "1", title: "Queen II", account: account))
        context.insert(Artist(remoteId: "2", name: "Queen", account: account))
        context.insert(Album(remoteId: "3", title: "Déjà Vu", account: account))
        context.insert(Playlist(remoteId: "4", name: "Road Trip", account: account))
        context.insert(Song(remoteId: "5", title: "Road", account: account))
        try context.save()

        func found(_ name: String) throws -> String {
            switch try LibraryNameMatch.anything(named: name, in: context) {
            case .artist(let artist): "artist \(artist.name)"
            case .album(let album): "album \(album.title)"
            case .playlist(let playlist): "playlist \(playlist.name)"
            case .song(let song): "song \(song.title)"
            case nil: "nothing"
            }
        }
        XCTAssertEqual(try found("queen"), "artist Queen")
        XCTAssertEqual(try found("deja vu"), "album Déjà Vu")
        XCTAssertEqual(try found("Queen I"), "album Queen II")
        XCTAssertEqual(try found("road"), "song Road")
        XCTAssertEqual(try found("road tr"), "playlist Road Trip")
        XCTAssertEqual(try found("zebra"), "nothing")
    }

    func testCreditsAreSplitExceptInsideAKnownName() {
        let known: Set = ["Earth, Wind & Fire", "Simon & Garfunkel"]
        func split(_ credit: String) -> [String] { ArtistCreditNames.split(credit) { known.contains($0) } }
        XCTAssertEqual(split("Earth, Wind & Fire"), ["Earth, Wind & Fire"])
        XCTAssertEqual(split("Earth, Wind & Fire feat. The Emotions"), ["Earth, Wind & Fire", "The Emotions"])
        XCTAssertEqual(split("Sia & Simon & Garfunkel"), ["Sia", "Simon & Garfunkel"])
        XCTAssertEqual(split("Alpha, Beta & Gamma"), ["Alpha", "Beta", "Gamma"])
        XCTAssertEqual(split("Alpha"), ["Alpha"])
        XCTAssertEqual(split("  "), [])
        XCTAssertTrue(ArtistCreditNames.hasSeveral("A x B"))
        XCTAssertFalse(ArtistCreditNames.hasSeveral("Max"))
    }

    private func makeLibrary() throws -> (ModelContext, Account) {
        storage = PersistentStorage(inMemory: true)
        let repository = LibraryRepository(storage: storage)
        let account = try repository.getOrCreateAccount(
            info: AccountInfo(serverURL: "https://names.test", username: "vera"), apiType: .subsonic
        )
        return (repository.context, account)
    }
}
