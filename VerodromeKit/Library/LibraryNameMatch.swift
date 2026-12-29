import Foundation
import SwiftData

/// Finds what a spoken, typed or linked name stands for in the library on screen.
public enum LibraryNameMatch {
    public enum Found {
        case artist(Artist)
        case album(Album)
        case playlist(Playlist)
        case song(Song)
    }

    /// Whether two names are the same but for capitals and accents, which speech doesn't have.
    public static func isSame(_ one: String, _ other: String) -> Bool {
        one.compare(other, options: [.caseInsensitive, .diacriticInsensitive]) == .orderedSame
    }

    /// The item called `name`, or else the first whose name has it in it.
    public static func best<Item>(_ items: [Item], named name: String, by title: (Item) -> String) -> Item? {
        items.first { isSame(title($0), name) }
            ?? items.first { title($0).localizedStandardContains(name) }
    }

    @MainActor
    public static func artist(named name: String, in context: ModelContext) throws -> Artist? {
        best(try all(SortDescriptor(\Artist.sortName), in: context), named: name, by: \.name)
    }

    @MainActor
    public static func album(named name: String, in context: ModelContext) throws -> Album? {
        best(try all(SortDescriptor(\Album.sortTitle), in: context), named: name, by: \.title)
    }

    @MainActor
    public static func playlist(named name: String, in context: ModelContext) throws -> Playlist? {
        best(try all(SortDescriptor(\Playlist.sortName), in: context), named: name, by: \.name)
    }

    /// What is called exactly `name`, and only without that something with it in its name:
    /// "Queen" is the band before it is the album "Queen II".
    @MainActor
    public static func anything(named name: String, in context: ModelContext) throws -> Found? {
        let artists = try all(SortDescriptor(\Artist.sortName), in: context)
        let albums = try all(SortDescriptor(\Album.sortTitle), in: context)
        let playlists = try all(SortDescriptor(\Playlist.sortName), in: context)
        let songs = try songs(matching: name, in: context)

        if let artist = artists.first(where: { isSame($0.name, name) }) { return .artist(artist) }
        if let album = albums.first(where: { isSame($0.title, name) }) { return .album(album) }
        if let playlist = playlists.first(where: { isSame($0.name, name) }) { return .playlist(playlist) }
        if let song = songs.first(where: { isSame($0.title, name) }) { return .song(song) }
        if let album = best(albums, named: name, by: \.title) { return .album(album) }
        if let artist = best(artists, named: name, by: \.name) { return .artist(artist) }
        if let playlist = best(playlists, named: name, by: \.name) { return .playlist(playlist) }
        return songs.first.map { .song($0) }
    }

    /// Songs with `query` in their title or artist, those called exactly that first.
    @MainActor
    public static func songs(matching query: String, in context: ModelContext) throws -> [Song] {
        let found = try LibraryScope.current.fetch(
            FetchDescriptor<Song>(
                predicate: #Predicate<Song> { song in
                    song.title.localizedStandardContains(query)
                        || song.artistName?.localizedStandardContains(query) == true
                },
                sortBy: [SortDescriptor(\.sortTitle)]
            ),
            in: context
        )
        return found.filter { isSame($0.title, query) } + found.filter { !isSame($0.title, query) }
    }

    @MainActor
    private static func all<Model: LibraryListed>(
        _ order: SortDescriptor<Model>,
        in context: ModelContext
    ) throws -> [Model] {
        try LibraryScope.current.fetch(FetchDescriptor<Model>(sortBy: [order]), in: context)
    }
}

/// Splits what a song's tags say about its artists into the artists.
public enum ArtistCreditNames {
    private static let separators = [
        " feat. ", " feat ", " featuring ", " ft. ", " ft ",
        " vs. ", " vs ", " x ", " / ", " & ", ", "
    ]

    /// "A & B feat. C" is three artists. A name with a separator in it ("Earth, Wind & Fire")
    /// stays whole when `isArtist` knows it.
    public static func split(_ credit: String, isArtist: (String) -> Bool) -> [String] {
        let whole = credit.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !whole.isEmpty else { return [] }
        let pieces = pieces(of: whole)
        guard pieces.count > 1 else { return pieces.map(\.name) }

        var names: [String] = []
        var start = 0
        while start < pieces.count {
            // The longest run of pieces that is one artist's name, or the piece by itself.
            let end = stride(from: pieces.count - 1, to: start, by: -1).first { end in
                isArtist(joined(pieces[start...end]))
            } ?? start
            names.append(joined(pieces[start...end]))
            start = end + 1
        }
        return names.filter { !$0.isEmpty }
    }

    /// Whether `split` could make more than one name of it.
    public static func hasSeveral(_ credit: String) -> Bool {
        separators.contains { credit.contains($0) }
    }

    private struct Piece {
        var name: String
        /// What stood between this piece and the next one.
        var separator = ""
    }

    private static func pieces(of credit: String) -> [Piece] {
        var pieces: [Piece] = []
        var rest = Substring(credit)
        while !rest.isEmpty {
            let next = separators
                .compactMap { separator in rest.range(of: separator).map { (separator, $0) } }
                .min { ($0.1.lowerBound, $1.0.count) < ($1.1.lowerBound, $0.0.count) }
            guard let (separator, range) = next else { break }
            pieces.append(Piece(name: String(rest[..<range.lowerBound]), separator: separator))
            rest = rest[range.upperBound...]
        }
        pieces.append(Piece(name: String(rest)))
        return pieces
    }

    private static func joined(_ pieces: ArraySlice<Piece>) -> String {
        var text = ""
        for (offset, piece) in pieces.enumerated() {
            text += piece.name
            if offset < pieces.count - 1 { text += piece.separator }
        }
        return text.trimmingCharacters(in: .whitespacesAndNewlines)
    }
}
