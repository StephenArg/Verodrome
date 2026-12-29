import CarPlay
import SwiftData
import VerodromeKit

/// One row of an A–Z list, read off the main thread.
struct CarPlayRow: Sendable {
    let id: String
    let title: String
    var detail: String?
    var artworkToken: String?
    /// The title without upper case and accents, which the store sorts by.
    let sortTitle: String
    /// Songs only.
    var queueItem: QueueItem?
}

typealias CarPlayRowGroup = IndexedListLayout.Group<CarPlayRow>

/// An A–Z list on its way to the screen.
struct CarPlayIndexedList {
    let title: String
    /// What the rows are, in the plural.
    let noun: String
    let artworkKind: ArtworkKind
    /// Shown first, above the letters.
    var favorites: [CarPlayRow] = []
    var groups: [CarPlayRowGroup]
    let onSelect: @MainActor (CarPlayRow) async -> Void

    /// Every row below the favorites, in display order.
    var rows: [CarPlayRow] { groups.flatMap(\.items) }

    /// One of its groups as a list of its own.
    func opened(_ group: CarPlayRowGroup) -> CarPlayIndexedList {
        CarPlayIndexedList(title: title, noun: noun, artworkKind: artworkKind, groups: [group], onSelect: onSelect)
    }
}

/// The lists behind the Library tab, with a letter index along the side.
extension CarPlayCatalog {
    /// Up to this many rows are quicker to scroll through than to find by letter.
    private static let unindexedRowCount = 20
    /// As on the phone: a song picked from the whole library brings the next ones along.
    private static let songWindow = 40
    private static let openingIcon = CarPlayArtwork.libraryRowIcon("list.bullet")

    // MARK: - Lists

    func pushPlaylists() async {
        await pushIndexed("Playlists") { catalog, filter in
            let favorites = await Self.rows { context in
                let playlists = try filter.fetch(
                    FetchDescriptor<Playlist>(predicate: #Predicate { $0.isFavorite == true }), in: context
                )
                return Playlist.arrangedFavorites(playlists).map(Self.row)
            }
            let groups = await Self.groups { context in
                try filter.fetch(FetchDescriptor<Playlist>(sortBy: [SortDescriptor(\.sortName)]), in: context)
                    .filter { !$0.isFavorite }
                    .map(Self.row)
            }
            return CarPlayIndexedList(
                title: "Playlists", noun: "playlists", artworkKind: .playlist, favorites: favorites, groups: groups
            ) { [weak catalog] in await catalog?.playPlaylist(compoundRemoteId: $0.id) }
        }
    }

    func pushArtists() async {
        await pushIndexed("Artists") { catalog, filter in
            let groups = await Self.groups { context in
                let artists = try filter.fetch(
                    FetchDescriptor<Artist>(sortBy: [SortDescriptor(\.sortName)]), in: context
                )
                // An artist that two mixed libraries have is one row, which plays both.
                return filter.groupedByName(artists, name: \.sortName)
                    .map { namesakes in
                        let artist = namesakes[0]
                        return CarPlayRow(
                            id: artist.compoundRemoteId,
                            title: artist.name,
                            detail: Self.count(namesakes.reduce(0) { $0 + $1.albumCount }, "albums"),
                            artworkToken: artist.coverID,
                            sortTitle: artist.sortName.isEmpty ? artist.name : artist.sortName
                        )
                    }
            }
            return CarPlayIndexedList(
                title: "Artists", noun: "artists", artworkKind: .artist, groups: groups
            ) { [weak catalog] in await catalog?.playArtist(compoundRemoteId: $0.id) }
        }
    }

    func pushAllAlbums() async {
        await AlbumExplicitTrackSync.backfillIfNeeded()
        await pushIndexed("Albums") { catalog, filter in
            let groups = await Self.groups { context in
                try filter.fetch(
                    FetchDescriptor<Album>(sortBy: [SortDescriptor(\.sortTitle), SortDescriptor(\.year, order: .reverse)]),
                    in: context
                )
                .map(Self.row)
            }
            return Self.albumList("Albums", groups: groups, catalog: catalog)
        }
    }

    func pushSongs() async {
        let hidesExplicit = SettingsStore.shared.hideExplicitSongs
        await pushIndexed("Songs") { catalog, filter in
            let groups = await Self.songGroups(nil, in: filter, hidesExplicit: hidesExplicit)
            let songs = groups.flatMap(\.items)
            return CarPlayIndexedList(
                title: "Songs", noun: "songs", artworkKind: .album, groups: groups
            ) { [weak catalog] row in
                // Unshuffled, so that shuffle left on elsewhere doesn't mix up what follows.
                let start = songs.firstIndex { $0.id == row.id } ?? 0
                catalog?.play(
                    songs[start...].prefix(Self.songWindow).compactMap(\.queueItem),
                    shuffle: .off,
                    origin: .song(row.title)
                )
            }
        }
    }

    func pushFavorites() async {
        let hidesExplicit = SettingsStore.shared.hideExplicitSongs
        await pushIndexed("Favorites") { catalog, filter in
            let groups = await Self.songGroups(
                #Predicate { $0.isFavorite == true }, in: filter, hidesExplicit: hidesExplicit
            )
            return Self.songList("Favorites", groups: groups, catalog: catalog)
        }
    }

    func pushDownloads() async {
        await pushIndexed("Downloads") { catalog, filter in
            let groups = await Self.songGroups(#Predicate { $0.relFilePath != nil }, in: filter)
            return Self.songList("Downloads", groups: groups, catalog: catalog)
        }
    }

    func pushGenres() async {
        await pushIndexed("Genres") { catalog, filter in
            let groups = await Self.groups { context in
                let genres = try filter.fetch(FetchDescriptor<Genre>(), in: context)
                return filter.groupedByName(genres) { $0.name.folding(options: .caseInsensitive, locale: nil) }
                    .map { namesakes in
                        let genre = namesakes[0]
                        let albums = namesakes.reduce(0) { $0 + $1.albumCount }
                        let songs = namesakes.reduce(0) { $0 + $1.songCount }
                        return CarPlayRow(
                            id: genre.compoundRemoteId,
                            title: genre.name,
                            detail: albums > 0
                                ? Self.count(albums, "albums")
                                : songs > 0 ? Self.count(songs, "songs") : nil,
                            artworkToken: genre.coverID,
                            sortTitle: genre.name.folding(
                                options: [.caseInsensitive, .diacriticInsensitive], locale: .current
                            )
                        )
                    }
                    .sorted { $0.sortTitle < $1.sortTitle }
            }
            return CarPlayIndexedList(
                title: "Genres", noun: "genres", artworkKind: .album, groups: groups
            ) { [weak catalog] in await catalog?.pushGenre(named: $0.title) }
        }
    }

    /// Its albums, or its songs when the server only puts genres on those.
    private func pushGenre(named name: String) async {
        await AlbumExplicitTrackSync.backfillIfNeeded()
        let hidesExplicit = SettingsStore.shared.hideExplicitSongs
        await pushIndexed(name) { catalog, filter in
            let albums = await Self.groups { context in
                try filter.fetch(
                    FetchDescriptor<Album>(
                        predicate: #Predicate { $0.genreName == name },
                        sortBy: [SortDescriptor(\.sortTitle), SortDescriptor(\.year, order: .reverse)]
                    ),
                    in: context
                )
                // An album with nothing left to play once its explicit songs are hidden.
                .filter { album in
                    !hidesExplicit || !album.hasExplicitTrack || album.songs.isEmpty
                        || album.songs.listed.contains { !$0.isLyricsExplicit }
                }
                .map(Self.row)
            }
            guard albums.isEmpty else { return Self.albumList(name, groups: albums, catalog: catalog) }
            let songs = await Self.songGroups(
                #Predicate { $0.genreName == name }, in: filter, hidesExplicit: hidesExplicit
            )
            return Self.songList(name, groups: songs, origin: .genre(name), catalog: catalog)
        }
    }

    private static func albumList(
        _ title: String,
        groups: [CarPlayRowGroup],
        catalog: CarPlayCatalog
    ) -> CarPlayIndexedList {
        CarPlayIndexedList(title: title, noun: "albums", artworkKind: .album, groups: groups) { [weak catalog] in
            await catalog?.playAlbum(compoundRemoteId: $0.id)
        }
    }

    /// Picking a song queues the whole list, from that song on.
    private static func songList(
        _ title: String,
        groups: [CarPlayRowGroup],
        origin: QueueOrigin? = nil,
        catalog: CarPlayCatalog
    ) -> CarPlayIndexedList {
        let songs = groups.flatMap(\.items)
        return CarPlayIndexedList(title: title, noun: "songs", artworkKind: .album, groups: groups) { [weak catalog] row in
            catalog?.play(
                songs.compactMap(\.queueItem),
                startAt: songs.firstIndex { $0.id == row.id } ?? 0,
                origin: origin ?? .song(row.title)
            )
        }
    }

    // MARK: - Reading the library

    private nonisolated static func rows(
        _ read: @escaping @Sendable (ModelContext) throws -> [CarPlayRow]
    ) async -> [CarPlayRow] {
        do {
            return try await PersistentStorage.shared.backgroundActor.perform(read)
        } catch {
            CarPlayLog.error("reading a list failed: \(error.localizedDescription)")
            return []
        }
    }

    /// The rows by first letter, A–Z, then everything else under "#".
    private nonisolated static func groups(
        _ read: @escaping @Sendable (ModelContext) throws -> [CarPlayRow]
    ) async -> [CarPlayRowGroup] {
        let other = "#"
        return AlphabetSectioning.group(await rows(read), order: AlphabetSectioning.letterSections + [other]) { row in
            let initial = row.sortTitle.sectionInitial
            return AlphabetSectioning.symbolSections.contains(initial) ? other : initial
        }
        .map { CarPlayRowGroup(title: $0.letter, indexTitle: $0.letter, items: $0.items) }
    }

    private nonisolated static func songGroups(
        _ predicate: Predicate<Song>?,
        in filter: LibraryFilter,
        hidesExplicit: Bool = false
    ) async -> [CarPlayRowGroup] {
        await groups { context in
            try filter.fetch(
                FetchDescriptor<Song>(predicate: predicate, sortBy: [SortDescriptor(\.sortTitle)]), in: context
            )
                .filter { !(hidesExplicit && $0.isLyricsExplicit) }
                .map { song in
                    CarPlayRow(
                        id: song.compoundRemoteId,
                        title: song.title,
                        detail: carPlayArtistDetail(
                            song.artistName ?? song.artist?.name,
                            isExplicit: song.isLyricsExplicit
                        ),
                        artworkToken: song.displayCoverID,
                        sortTitle: song.sortTitle.isEmpty ? song.title : song.sortTitle,
                        queueItem: QueueItem.from(song)
                    )
                }
        }
    }

    private nonisolated static func row(_ album: Album) -> CarPlayRow {
        CarPlayRow(
            id: album.compoundRemoteId,
            title: album.title,
            detail: carPlayArtistDetail(
                album.artistName ?? album.artist?.name,
                isExplicit: album.hasExplicitTrack
            ),
            artworkToken: album.coverID,
            sortTitle: album.sortTitle.isEmpty ? album.title : album.sortTitle
        )
    }

    private nonisolated static func row(_ playlist: Playlist) -> CarPlayRow {
        CarPlayRow(
            id: playlist.compoundRemoteId,
            title: playlist.name,
            detail: "\(playlist.songCount) songs",
            artworkToken: playlist.displayCoverID,
            sortTitle: playlist.sortName.isEmpty ? playlist.name : playlist.sortName
        )
    }

    /// "1 album", "12 albums".
    private nonisolated static func count(_ count: Int, _ noun: String) -> String {
        "\(count) \(count == 1 ? String(noun.dropLast()) : noun)"
    }

    // MARK: - Showing a list

    /// Reads a list and opens it, unless another one was picked in the meantime.
    private func pushIndexed(
        _ title: String,
        load: (CarPlayCatalog, LibraryFilter) async -> CarPlayIndexedList
    ) async {
        listRequest += 1
        let request = listRequest
        guard isSignedIn else {
            pushEmpty(title: title)
            return
        }
        let list = await load(self, LibraryScope.current)
        guard request == listRequest else { return }
        push(list)
    }

    private func push(_ list: CarPlayIndexedList, group: String? = nil) {
        guard let interfaceController else {
            CarPlayLog.error("push(\(list.title)) dropped: no interface controller")
            return
        }
        // A row that opens more needs room for one more screen above this one.
        let opensMore = interfaceController.templates.count + 1 < CarPlaySceneDelegate.templateDepthLimit
        let title = group.map { "\(list.title): \($0)" } ?? list.title
        let template = CPListTemplate(title: title, sections: sections(for: list, limit: itemCap, opensMore: opensMore))
        push(withNowPlayingButton(template), title: title)
    }

    func sections(for list: CarPlayIndexedList, limit: Int, opensMore: Bool) -> [CPListSection] {
        // Half the screen at most, so that a long row of favorites leaves room for the rest.
        let favoriteLimit = list.groups.isEmpty ? limit : max(1, limit / 2)
        let favorites = CarPlayRowGroup(title: "Favorites", indexTitle: nil, items: list.favorites)
        var favoriteRows: [CPListItem] = []
        if list.favorites.count <= favoriteLimit {
            favoriteRows = favorites.items.map { item(for: $0, in: list) }
        } else {
            favoriteRows = favorites.items.prefix(favoriteLimit - 1).map { item(for: $0, in: list) }
            favoriteRows.append(openingItem(for: favorites, in: list))
        }

        let parts = IndexedListLayout.sections(
            list.groups, limit: limit - favoriteRows.count, opensMore: opensMore, key: \.sortTitle
        )
        let rowCount = list.groups.reduce(0) { $0 + $1.items.count }
        guard rowCount + favoriteRows.count > 0 else { return [CPListSection(items: [emptyItem()])] }

        var sections: [CPListSection] = []
        if !favoriteRows.isEmpty {
            sections.append(CPListSection(items: favoriteRows, header: "Favorites", sectionIndexTitle: nil))
        }
        func rows(_ part: IndexedListLayout.Section<CarPlayRow>) -> [CPListItem] {
            let shown = part.group.items.prefix(part.shownCount).map { item(for: $0, in: list) }
            return part.isComplete ? shown : shown + [openingItem(for: part.group, in: list)]
        }
        let hasLetters = parts.count > 1 && parts.contains { $0.group.indexTitle != nil }
        if hasLetters, rowCount > Self.unindexedRowCount {
            sections += parts.map {
                CPListSection(items: rows($0), header: $0.group.title, sectionIndexTitle: $0.group.indexTitle)
            }
        } else if rowCount > 0 {
            sections.append(CPListSection(
                items: parts.flatMap(rows),
                header: favoriteRows.isEmpty ? nil : list.title,
                sectionIndexTitle: nil
            ))
        }
        return sections
    }

    private func item(for row: CarPlayRow, in list: CarPlayIndexedList) -> CPListItem {
        let item = CPListItem(text: row.title, detailText: row.detail)
        // CarPlay shows a spinner on the row until `completion`.
        item.handler = { _, completion in
            Task { @MainActor in
                await list.onSelect(row)
                completion()
            }
        }
        applyListArtwork(item, token: row.artworkToken, kind: list.artworkKind)
        return item
    }

    /// "All of S", or "A–C" where there isn't a row for every letter.
    private func openingItem(for group: CarPlayRowGroup, in list: CarPlayIndexedList) -> CPListItem {
        let isRange = group.title.contains("–")
        let item = CPListItem(
            text: isRange ? group.title : "All of \(group.title)",
            detailText: Self.count(group.items.count, list.noun),
            image: Self.openingIcon,
            accessoryImage: nil,
            accessoryType: .disclosureIndicator
        )
        item.handler = { [weak self] _, completion in
            Task { @MainActor in
                self?.push(list.opened(group), group: group.title)
                completion()
            }
        }
        return item
    }
}
