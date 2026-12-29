import CarPlay
import SwiftData
import UIKit
import VerodromeKit

@MainActor
final class CarPlayCatalog {
    weak var interfaceController: CPInterfaceController?
    var onDidStartPlayback: (() -> Void)?
    var onOpenSearch: (() -> Void)?
    var onSearchQuery: ((String) -> Void)?
    var onOpenNowPlaying: (() -> Void)?
    private weak var queueTemplate: CPListTemplate?
    private weak var playlistMembershipTemplate: CPListTemplate?
    /// The song the add-to-playlist list was opened for. It stays that song's list when the
    /// next one starts.
    private var membershipSongId: String?
    private var playlistToggleInFlight: Set<String> = []
    /// Counts the lists opened from the Library tab. Only the latest one is shown.
    var listRequest = 0

    var itemCap: Int { min(200, CPListTemplate.maximumItemCount) }
    private var imageRowCap: Int { max(1, Int(CPMaximumNumberOfGridImages)) }
    /// Recently Played is a 2-column condensed grid, so 6 tiles is 3 visible rows.
    /// Filling all `imageRowCap` slots pushes the sections below it off-screen.
    private var homeGridCap: Int { min(6, imageRowCap) }
    /// Single-line strips cost a fixed height no matter how many tiles they hold, so
    /// supply extras for wide screens — CarPlay trims to whatever fits the width.
    private var homeStripCap: Int { min(8, imageRowCap) }

    // MARK: - Tabs

    /// Same columns as the finished Home. Cached covers attach immediately; missing
    /// tiles get a square placeholder so the tab never flashes Library-style rows.
    func makeHomeTemplateSync() -> CPListTemplate {
        homeTemplate(sections: makeHomeSectionsFromCache())
    }

    func makeHomeTemplate() async -> CPListTemplate {
        homeTemplate(sections: await makeHomeSectionsLoaded())
    }

    func makeHomeSectionsFromCache() -> [CPListSection] {
        makeHomeSections { token, _ in
            CarPlayArtwork.cachedOrPlaceholder(token: token, size: ArtworkPixelSize.grid)
        }
    }

    func makeHomeSectionsLoaded() async -> [CPListSection] {
        await AlbumExplicitTrackSync.backfillIfNeeded()
        let recents = recentsHomeTiles()
        let added = Array(newestAlbums().prefix(homeStripCap))
        let playlists = homePlaylists()
        var requests: [(token: String?, kind: ArtworkKind)] = []
        requests.append(contentsOf: recents.map { ($0.artworkToken, $0.artworkKind) })
        requests.append(contentsOf: added.map { ($0.coverID, .album) })
        requests.append(contentsOf: playlists.map { ($0.displayCoverID, .playlist) })
        let images = await CarPlayArtwork.loadCovers(requests, size: ArtworkPixelSize.grid)
        let recentsArt = Array(images.prefix(recents.count))
        let addedArt = Array(images.dropFirst(recents.count).prefix(added.count))
        let playlistArt = Array(images.dropFirst(recents.count + added.count))
        return makeHomeSections(
            recents: recents,
            recentsArt: recentsArt,
            added: added,
            addedArt: addedArt,
            playlists: playlists,
            playlistArt: playlistArt
        )
    }

    /// Home tiles at grid size, Recents rows at thumbnail — the windows CarPlay shows.
    func artworkWarmRequests() -> [CarPlayArtworkRequest] {
        var seen = Set<String>()
        var requests: [CarPlayArtworkRequest] = []
        func add(_ token: String?, kind: ArtworkKind, size: Int) {
            guard let token, !token.isEmpty else { return }
            let key = "\(token)|s\(size)"
            guard seen.insert(key).inserted else { return }
            requests.append(CarPlayArtworkRequest(token: token, kind: kind, size: size))
        }
        for tile in recentsHomeTiles() {
            add(tile.artworkToken, kind: tile.artworkKind, size: ArtworkPixelSize.grid)
        }
        for album in newestAlbums().prefix(homeStripCap) {
            add(album.coverID, kind: .album, size: ArtworkPixelSize.grid)
        }
        for playlist in homePlaylists() {
            add(playlist.displayCoverID, kind: .playlist, size: ArtworkPixelSize.grid)
        }
        for recent in resolvedRecents() {
            add(recent.artworkToken, kind: recent.artworkKind, size: ArtworkPixelSize.thumbnail)
        }
        return requests
    }

    /// Tab roots take no page title and no Now Playing button: the tab strip replaces
    /// the navigation bar, and CarPlay draws its own Now Playing button in the strip's
    /// top-right while audio plays (only for tab bars of 4 tabs or fewer).
    private func homeTemplate(sections: [CPListSection]) -> CPListTemplate {
        let template = CPListTemplate(title: nil, sections: sections)
        template.tabTitle = "Home"
        template.tabImage = CarPlayArtwork.symbol("house.fill")
        return template
    }

    private func makeHomeSections(cover: (String?, ArtworkKind) -> UIImage) -> [CPListSection] {
        let recents = recentsHomeTiles()
        let added = Array(newestAlbums().prefix(homeStripCap))
        let playlists = homePlaylists()
        return makeHomeSections(
            recents: recents,
            recentsArt: recents.map { cover($0.artworkToken, $0.artworkKind) },
            added: added,
            addedArt: added.map { cover($0.coverID, .album) },
            playlists: playlists,
            playlistArt: playlists.map { cover($0.displayCoverID, .playlist) }
        )
    }

    private func makeHomeSections(
        recents: [ResolvedRecent],
        recentsArt: [UIImage],
        added: [Album],
        addedArt: [UIImage],
        playlists: [Playlist],
        playlistArt: [UIImage]
    ) -> [CPListSection] {
        var sections: [CPListSection] = []
        if !recents.isEmpty, !recentsArt.isEmpty {
            sections.append(CPListSection(items: [makeRecentsImageRow(tiles: recents, images: recentsArt)]))
        }
        if !added.isEmpty, let row = makeRecentAlbumsImageRow(
            title: "Recently Added",
            albums: added,
            images: addedArt
        ) {
            sections.append(CPListSection(items: [row]))
        }
        if !playlists.isEmpty {
            sections.append(CPListSection(items: [makePlaylistImageRow(playlists: playlists, images: playlistArt)]))
        }
        return sections
    }

    private func recentsHomeTiles() -> [ResolvedRecent] {
        var tiles = resolvedRecents()
        if tiles.isEmpty {
            RecentQueueStore.shared.reload()
            tiles = RecentQueueStore.shared.entries.map { entry in
                ResolvedRecent(
                    kind: entry.kind,
                    compoundRemoteId: entry.compoundRemoteId,
                    title: entry.title,
                    subtitle: entry.subtitle,
                    artworkToken: entry.artworkToken
                )
            }
        }
        if tiles.count < homeGridCap {
            tiles += randomFillTiles(
                excluding: Set(tiles.map(\.id)),
                count: homeGridCap - tiles.count
            )
        }
        return Array(tiles.prefix(homeGridCap))
    }

    private func homePlaylists() -> [Playlist] {
        Array(playlists().prefix(homeStripCap))
    }

    func makeRecentsTemplate() -> CPListTemplate {
        let template = CPListTemplate(title: nil, sections: recentsSections())
        template.tabTitle = "Recents"
        template.tabImage = CarPlayArtwork.symbol("clock.fill")
        return template
    }

    func recentsSections() -> [CPListSection] {
        let items = recentsItems()
        let rows = items.isEmpty ? [emptyItem()] : items
        return [CPListSection(items: rows)]
    }

    /// List tab (allowed in the tab bar). iOS 26 audio CarPlay cannot push
    /// `CPSearchTemplate`, so recent terms push a results list instead.
    /// The assistant cell is the system “Ask Siri to Play Audio” row; spoken
    /// names are handled as search queries via `INPlayMediaIntent`.
    func makeSearchTabTemplate() -> CPListTemplate {
        let template = CPListTemplate(title: nil, sections: searchRecentsSections())
        template.tabTitle = "Search"
        template.tabImage = CarPlayArtwork.symbol("magnifyingglass")
        template.emptyViewTitleVariants = ["Search"]
        template.emptyViewSubtitleVariants = ["Recent searches appear here"]
        template.assistantCellConfiguration = CPAssistantCellConfiguration(
            position: .top,
            visibility: .always,
            assistantAction: .playMedia
        )
        return template
    }

    func searchRecentsSections() -> [CPListSection] {
        let recents = (UserDefaults.standard.array(forKey: "search.recentTerms") as? [String]) ?? []
        var items: [CPListItem] = []
        for term in recents.prefix(8) {
            let trimmed = term.trimmingCharacters(in: .whitespacesAndNewlines)
            guard !trimmed.isEmpty else { continue }
            let item = CPListItem(
                text: Self.truncated(trimmed, limit: 40) ?? trimmed,
                detailText: "Recent search",
                image: CarPlayArtwork.libraryRowIcon("clock")
            )
            item.handler = { [weak self] _, completion in
                completion()
                Task { @MainActor in
                    self?.onSearchQuery?(trimmed)
                }
            }
            items.append(item)
        }
        return [CPListSection(items: items)]
    }

    func makeLibraryTemplate() -> CPListTemplate {
        let categories: [(LibraryCategory, String)] = [
            (.playlists, "Playlists"),
            (.artists, "Artists"),
            (.albums, "Albums"),
            (.songs, "Songs"),
            (.genres, "Genres"),
            (.favorites, "Favorites"),
            (.downloads, "Downloads"),
            (.podcasts, "Podcasts")
        ]
        let search = CPListItem(
            text: "Search",
            detailText: "Songs, albums, artists, playlists",
            image: CarPlayArtwork.libraryRowIcon("magnifyingglass")
        )
        search.handler = { [weak self] _, completion in
            completion()
            Task { @MainActor in
                self?.onOpenSearch?()
            }
        }
        let items: [CPListItem] = [search, makeShuffleAllItem()] + categories.map { category, title in
            let item = CPListItem(
                text: title,
                detailText: nil,
                image: CarPlayArtwork.libraryCategoryIcon(category)
            )
            item.handler = { [weak self] _, completion in
                Task { @MainActor in
                    await self?.pushLibraryCategory(category)
                    completion()
                }
            }
            return item
        }
        let template = CPListTemplate(title: nil, sections: [CPListSection(items: items)])
        template.tabTitle = "Library"
        template.tabImage = CarPlayArtwork.symbol("square.stack.fill")
        return template
    }

    // MARK: - Home

    /// SwiftData is on disk before `VerodromeKit.initialize()` finishes. Home paints
    /// from this so the recents / added / playlist columns exist on the first frame.
    private func catalogRepository() -> LibraryRepository {
        VerodromeKit.shared.repository() ?? LibraryRepository(storage: PersistentStorage.shared)
    }

    var isSignedIn: Bool { AccountStore.shared.activeAccountKey() != nil }

    /// Favorites first, as on the phone.
    private func playlists() -> [Playlist] {
        guard isSignedIn else { return [] }
        return (try? catalogRepository().fetchPlaylists(in: LibraryScope.current)) ?? []
    }

    private func makeShuffleAllItem() -> CPListItem {
        let shuffle = CPListItem(
            text: "Shuffle All",
            detailText: "Play the library",
            image: CarPlayArtwork.libraryRowIcon("shuffle")
        )
        shuffle.handler = { [weak self] _, completion in
            Task { @MainActor in
                await self?.shuffleAll()
                completion()
            }
        }
        return shuffle
    }

    private func playHomeTile(_ tile: ResolvedRecent) async {
        switch tile.kind {
        case .album:
            await playAlbum(compoundRemoteId: tile.compoundRemoteId)
        case .playlist:
            await playPlaylist(compoundRemoteId: tile.compoundRemoteId)
        }
    }

    private func randomFillTiles(excluding: Set<String>, count: Int) -> [ResolvedRecent] {
        guard count > 0 else { return [] }
        var pool: [ResolvedRecent] = []
        var seen = excluding
        func append(_ tile: ResolvedRecent) {
            guard seen.insert(tile.id).inserted else { return }
            pool.append(tile)
        }
        for playlist in playlists() {
            append(ResolvedRecent(playlist: playlist))
        }
        for album in newestAlbums() {
            append(ResolvedRecent(album: album))
        }
        if pool.count < count {
            for album in someAlbums(80) {
                append(ResolvedRecent(album: album))
            }
        }
        return Array(pool.shuffled().prefix(count))
    }

    private func makeRecentAlbumsImageRow(
        title: String,
        albums: [Album],
        images: [UIImage]
    ) -> CPListImageRowItem? {
        let slice = Array(albums.prefix(homeStripCap))
        guard !slice.isEmpty else { return nil }
        let ids = slice.map(\.compoundRemoteId)
        return makeImageRow(
            title: title,
            style: .strip,
            images: images,
            titles: slice.map(\.title),
            subtitles: slice.map {
                carPlayArtistDetail($0.artistName ?? $0.artist?.name, isExplicit: $0.hasExplicitTrack)
            },
            onSelect: { [weak self] index in
                if ids.indices.contains(index) {
                    await self?.playAlbum(compoundRemoteId: ids[index])
                }
            },
            onSeeAll: { [weak self] in self?.pushNewestAlbums() }
        )
    }

    private func makeRecentsImageRow(tiles: [ResolvedRecent], images: [UIImage]) -> CPListImageRowItem {
        makeImageRow(
            title: "Recently Played",
            style: .grid,
            images: images,
            titles: tiles.map(\.title),
            subtitles: tiles.map(\.subtitle),
            onSelect: { [weak self] index in
                if tiles.indices.contains(index) {
                    await self?.playHomeTile(tiles[index])
                }
            },
            onSeeAll: { [weak self] in self?.pushRecents() }
        )
    }

    private func makePlaylistImageRow(playlists: [Playlist], images: [UIImage]) -> CPListImageRowItem {
        let ids = playlists.map(\.compoundRemoteId)
        return makeImageRow(
            title: "Playlists",
            style: .strip,
            images: images,
            titles: playlists.map(\.name),
            subtitles: playlists.map { ResolvedRecent.artistLine(from: $0) },
            onSelect: { [weak self] index in
                if ids.indices.contains(index) {
                    await self?.playPlaylist(compoundRemoteId: ids[index])
                }
            },
            onSeeAll: { [weak self] in Task { await self?.pushPlaylists() } }
        )
    }

    private enum HomeRowStyle {
        /// Condensed elements wrapped over multiple lines: a 2-column grid of
        /// image-left / text-right tiles.
        case grid
        /// Row elements on a single line: large covers with the title and subtitle
        /// underneath, scrolling off the trailing edge.
        case strip
    }

    private func cap(for style: HomeRowStyle) -> Int {
        switch style {
        case .grid: homeGridCap
        case .strip: homeStripCap
        }
    }

    private func makeImageRow(
        title: String,
        style: HomeRowStyle,
        images: [UIImage],
        titles: [String],
        subtitles: [String?],
        onSelect: @escaping @MainActor (Int) async -> Void,
        onSeeAll: @escaping () -> Void
    ) -> CPListImageRowItem {
        let capped = min(images.count, cap(for: style))
        let tiles: [(image: UIImage, title: String, subtitle: String?)] = (0..<capped).map { index in
            let rawTitle = titles.indices.contains(index) ? titles[index] : nil
            let rawSubtitle = subtitles.indices.contains(index) ? subtitles[index] : nil
            return (
                images[index],
                Self.truncated(rawTitle) ?? " ",
                Self.truncated(rawSubtitle)
            )
        }
        let row: CPListImageRowItem
        if #available(iOS 26.0, *) {
            switch style {
            case .grid:
                let elements = tiles.map { tile in
                    CPListImageRowItemCondensedElement(
                        image: tile.image,
                        imageShape: .roundedRectangle,
                        title: tile.title,
                        subtitle: tile.subtitle,
                        accessorySymbolName: nil
                    )
                }
                row = CPListImageRowItem(text: title, condensedElements: elements, allowsMultipleLines: true)
            case .strip:
                let elements = tiles.map { tile in
                    CPListImageRowItemRowElement(
                        image: tile.image,
                        title: tile.title,
                        subtitle: tile.subtitle
                    )
                }
                row = CPListImageRowItem(text: title, elements: elements, allowsMultipleLines: false)
            }
        } else if #available(iOS 17.4, *) {
            row = CPListImageRowItem(
                text: title,
                images: tiles.map(\.image),
                imageTitles: tiles.map(\.title)
            )
        } else {
            row = CPListImageRowItem(text: title, images: tiles.map(\.image))
        }
        row.handler = { _, completion in
            onSeeAll()
            completion()
        }
        row.listImageRowHandler = { _, index, completion in
            Task { @MainActor in
                await onSelect(index)
                completion()
            }
        }
        return row
    }

    // MARK: - Library drill-in

    private func pushLibraryCategory(_ category: LibraryCategory) async {
        switch category {
        case .playlists: await pushPlaylists()
        case .artists: await pushArtists()
        case .albums: await pushAllAlbums()
        case .songs: await pushSongs()
        case .genres: await pushGenres()
        case .favorites: await pushFavorites()
        case .downloads: await pushDownloads()
        case .podcasts: pushPodcasts()
        default: break
        }
    }

    func pushRecents() {
        pushList(title: "Recents", items: recentsItems())
    }

    func pushNewestAlbums() {
        Task { @MainActor in
            await AlbumExplicitTrackSync.backfillIfNeeded()
            self.pushList(title: "Recently Added", items: self.albumItems(self.newestAlbums()))
        }
    }

    func pushPodcasts() {
        guard isSignedIn, let podcasts = try? LibraryScope.current.fetch(
            FetchDescriptor<Podcast>(sortBy: [SortDescriptor(\.sortTitle)]), in: catalogRepository().context
        ) else {
            pushEmpty(title: "Podcasts")
            return
        }
        let items: [CPListItem] = podcasts.prefix(itemCap).map { podcast in
            let item = CPListItem(text: podcast.title, detailText: podcast.author)
            let podcastID = podcast.compoundRemoteId
            let token = podcast.coverID
            item.handler = { [weak self] _, completion in
                Task { @MainActor in
                    await self?.playPodcast(compoundRemoteId: podcastID)
                    completion()
                }
            }
            applyListArtwork(item, token: token, kind: .podcast)
            return item
        }
        pushList(title: "Podcasts", items: Array(items))
    }

    func pushQueue() {
        let template = CPListTemplate(title: "Queue", sections: makeQueueSections())
        queueTemplate = template
        guard let interfaceController else {
            CarPlayLog.error("pushList(Queue) dropped: no interface controller")
            return
        }
        let depth = interfaceController.templates.count
        interfaceController.pushTemplate(template, animated: true) { success, error in
            guard !success else { return }
            CarPlayLog.error(
                "pushList(Queue) failed at depth \(depth): \(error?.localizedDescription ?? "unknown error")"
            )
        }
    }

    func refreshQueueIfPresented() {
        guard let queueTemplate,
              let interfaceController,
              interfaceController.templates.contains(where: { $0 === queueTemplate })
        else { return }
        queueTemplate.updateSections(makeQueueSections())
    }

    /// Non-smart playlists for the playing song. Membership is the trailing circle.
    func pushPlaylistMembership() {
        if let playlistMembershipTemplate,
           let interfaceController,
           interfaceController.templates.contains(where: { $0 === playlistMembershipTemplate }) {
            refreshPlaylistMembershipIfPresented()
            return
        }
        membershipSongId = currentSong()?.playableId
        let items = makePlaylistMembershipItems()
        let template = listTemplate(
            title: "Playlists",
            items: items,
            showsNowPlayingButton: false
        )
        template.emptyViewTitleVariants = ["Playlists"]
        template.emptyViewSubtitleVariants = ["No playlists you can edit"]
        playlistMembershipTemplate = template
        guard let interfaceController else {
            CarPlayLog.error("pushList(Playlists) dropped: no interface controller")
            return
        }
        let depth = interfaceController.templates.count
        interfaceController.pushTemplate(template, animated: true) { success, error in
            guard !success else { return }
            CarPlayLog.error(
                "pushList(Playlists) failed at depth \(depth): \(error?.localizedDescription ?? "unknown error")"
            )
        }
        // Playlists that were never opened don't say yet whether the song is in them.
        guard let songId = membershipSongId else { return }
        Task { [weak self] in
            await PlaylistMembershipIndex.shared.refresh(forAccount: ScopedID.accountKey(of: songId))
            self?.refreshPlaylistMembershipIfPresented()
        }
    }

    func refreshPlaylistMembershipIfPresented() {
        guard let playlistMembershipTemplate,
              let interfaceController,
              interfaceController.templates.contains(where: { $0 === playlistMembershipTemplate })
        else { return }
        playlistMembershipTemplate.updateSections([
            CPListSection(items: makePlaylistMembershipItems())
        ])
    }

    private func makePlaylistMembershipItems() -> [CPListItem] {
        guard let songId = membershipSongId else {
            return [emptyItem()]
        }
        let playlists = editablePlaylists(for: songId)
        guard !playlists.isEmpty else {
            let item = CPListItem(text: "No playlists you can edit", detailText: nil)
            item.handler = { _, completion in completion() }
            return [item]
        }
        let membership = PlaylistMembershipIndex.shared
        return Array(playlists.prefix(CPListTemplate.maximumItemCount)).map { playlist in
            let isMember = membership.isMember(songId: songId, playlistId: playlist.scopedId)
            let name = playlist.name
            let count = playlist.songCount
            let playlistID = playlist.compoundRemoteId
            let item = CPListItem(text: name, detailText: "\(count) songs")
            item.setAccessoryImage(CarPlayArtwork.playlistMembershipAccessory(isMember: isMember))
            item.handler = { [weak self] _, completion in
                completion()
                DispatchQueue.main.async {
                    Task { await self?.togglePlaylistMembership(compoundRemoteId: playlistID, songId: songId) }
                }
            }
            return item
        }
    }

    /// The ones on the song's own server.
    private func editablePlaylists(for songId: String) -> [Playlist] {
        let account = ScopedID.accountKey(of: songId)
        let rejected = LibraryActions.shared.playlistsRejectedByServer
        return playlists().filter {
            $0.accountKey == account && $0.isEditable && !$0.isSmart && !rejected.contains($0.scopedId)
        }
    }

    private func togglePlaylistMembership(compoundRemoteId: String, songId: String) async {
        guard !playlistToggleInFlight.contains(compoundRemoteId) else { return }
        guard let playlist = try? catalogRepository().fetchPlaylist(compoundRemoteId: compoundRemoteId),
              let song = VerodromeKit.shared.song(playableId: songId)
        else { return }

        playlistToggleInFlight.insert(compoundRemoteId)
        defer { playlistToggleInFlight.remove(compoundRemoteId) }

        let membership = PlaylistMembershipIndex.shared
        // Tapped before its songs had come in: adding one that is there already would put it
        // on the server a second time.
        if playlist.songCount > 0, playlist.items.isEmpty {
            _ = await CollectionSongs.songs(of: playlist)
            guard !playlist.items.isEmpty else {
                presentAlert("Couldn’t load this playlist")
                return
            }
            membership.invalidate()
            if playlist.items.contains(where: { $0.song?.playableId == songId }) { return }
        }
        let playlistId = playlist.scopedId
        let isMember = membership.isMember(songId: songId, playlistId: playlistId)
        do {
            try await membership.setMembership(songId: songId, playlistId: playlistId, isMember: !isMember) {
                refreshPlaylistMembershipIfPresented()
                if isMember {
                    try await LibraryActions.shared.removeSong(song, from: playlist)
                } else {
                    try await LibraryActions.shared.addSongs([song], to: playlist)
                }
            }
        } catch {
            _ = LibraryActions.shared.notePlaylistEditRejected(playlist, error: error)
            refreshPlaylistMembershipIfPresented()
        }
    }

    private func makeQueueSections() -> [CPListSection] {
        let items = makeQueueItems()
        guard !items.isEmpty else {
            return [CPListSection(items: [emptyItem()])]
        }
        let current = Array(items.prefix(1))
        let upcoming = Array(items.dropFirst())
        var sections = [
            CPListSection(items: current, header: "Now Playing", sectionIndexTitle: nil)
        ]
        if !upcoming.isEmpty {
            sections.append(CPListSection(items: upcoming, header: "Up Next", sectionIndexTitle: nil))
        }
        return sections
    }

    /// Current track first so it is on screen at the top. CarPlay has no scroll-to-row
    /// API and no persistent tap-selection; `isPlaying` is the supported highlight.
    private func makeQueueItems() -> [CPListItem] {
        guard let player = VerodromeKit.shared.player, !player.queue.isEmpty else { return [] }
        let queue = player.queue
        let start = max(0, min(player.currentIndex, queue.count - 1))
        let take = min(itemCap, queue.count)
        let progress: CGFloat? = {
            guard player.duration > 0 else { return nil }
            return CGFloat(min(max(player.currentTime / player.duration, 0), 1))
        }()
        return (0..<take).map { offset in
            let index = (start + offset) % queue.count
            let queueItem = queue[index]
            let item = CPListItem(
                text: queueItem.title,
                detailText: Self.artistDetail(queueItem.artistName, isExplicit: queueItem.isLyricsExplicit)
            )
            if offset == 0 {
                item.isPlaying = true
                item.playingIndicatorLocation = .trailing
                if let progress {
                    item.playbackProgress = progress
                }
            }
            let kind: ArtworkKind = queueItem.kind == .podcastEpisode ? .podcast : .album
            applyListArtwork(item, token: queueItem.artworkId, kind: kind)
            item.handler = { _, completion in
                Task { @MainActor in
                    VerodromeKit.shared.player?.jump(to: index)
                    completion()
                }
            }
            return item
        }
    }

    func pushPlayingAlbumOrPlaylist() async {
        let song = currentSong()
        if case .playlist(let name) = VerodromeKit.shared.player?.queueOrigin {
            // The queue only knows the name, which playlists of two accounts can share.
            let named = playlists().filter { $0.name == name }
            let membership = PlaylistMembershipIndex.shared
            let playlist = named.first { playlist in
                song.map { membership.isMember(songId: $0.playableId, playlistId: playlist.scopedId) } ?? false
            } ?? named.first
            if let playlist {
                let songs = await CollectionSongs.songs(of: playlist)
                pushList(title: playlist.name, items: songItems(songs, among: songs))
                return
            }
        }
        guard let album = song?.album else { return }
        let songs = CollectionSongs.shown(await CollectionSongs.songs(of: album))
        pushList(title: album.title, items: songItems(songs, among: songs))
    }

    func currentSong() -> Song? {
        guard let item = VerodromeKit.shared.player?.currentItem, item.kind == .song else { return nil }
        return VerodromeKit.shared.song(playableId: item.playableId)
    }

    // MARK: - Playback

    func playPlaylist(compoundRemoteId: String) async {
        let request = nextPlayRequest()
        guard let playlist = try? catalogRepository().fetchPlaylist(compoundRemoteId: compoundRemoteId) else {
            return
        }
        let items = await CollectionSongs.queueItems(of: playlist)
        guard start(items, request: request, origin: .playlist(playlist.name)) else { return }
        RecentQueueStore.shared.record(playlist: playlist)
    }

    func playAlbum(compoundRemoteId: String) async {
        let request = nextPlayRequest()
        guard let album = try? catalogRepository().fetchAlbum(compoundRemoteId: compoundRemoteId) else {
            return
        }
        let items = await CollectionSongs.queueItems(of: album)
        guard start(items, request: request, origin: .album(album.title)) else { return }
        RecentQueueStore.shared.record(album: album)
    }

    func playArtist(compoundRemoteId: String) async {
        let request = nextPlayRequest()
        guard let artist = try? catalogRepository().fetchArtist(compoundRemoteId: compoundRemoteId) else {
            return
        }
        // One that was never opened has none of its songs here yet. The rest of a known one
        // isn't worth waiting for in a car.
        if ArtistDiscography.songs(of: artist, albums: ArtistDiscography.albums(of: artist)).isEmpty {
            await ArtistDiscography.fetchMissingTracks(for: artist)
        }
        let songs = ArtistDiscography.songs(of: artist, albums: ArtistDiscography.albums(of: artist))
        _ = start(CollectionSongs.shown(songs).map(QueueItem.from), request: request, origin: .artist(artist.name))
    }

    /// Counts the collections tapped, whose songs may take a moment to come in. Only the
    /// latest one plays.
    private var playRequest = 0

    private func nextPlayRequest() -> Int {
        playRequest += 1
        return playRequest
    }

    /// False when something else was picked in the meantime, or there is nothing to play,
    /// which it says on screen.
    private func start(_ items: [QueueItem], request: Int, origin: QueueOrigin?) -> Bool {
        guard request == playRequest else { return false }
        guard !items.isEmpty else {
            presentAlert("Nothing to play here right now")
            return false
        }
        play(items, shuffle: .off, origin: origin)
        return true
    }

    func playSong(compoundRemoteId: String, among songs: [Song]) {
        let items = songs.map(QueueItem.from)
        let index = songs.firstIndex(where: { $0.compoundRemoteId == compoundRemoteId }) ?? 0
        let seed = items.indices.contains(index) ? items[index] : items.first
        play(items, startAt: index, origin: seed.map { .song($0.title) })
    }

    /// Same queue as the phone's Start Radio: the seed first, then similar songs.
    /// The seed is the song that was playing, which keeps playing while this loads;
    /// playback then moves on to the first similar song instead of replaying it.
    /// CarPlay has no toast, so a radio that can't start says why in an alert.
    func startRadio(seed: QueueItem) async {
        let request = nextPlayRequest()
        let outcome = await LibraryActions.shared.prepareRadioQueue(seed: seed)
        switch outcome {
        case .ready(let items):
            guard request == playRequest else { return }
            play(items, startAt: 1, shuffle: .off, origin: .song(seed.title))
        case .noSimilarSongs:
            presentAlert("No similar songs found")
        case .unavailable, .failed:
            presentAlert("Couldn't start radio")
        }
    }

    private func presentAlert(_ title: String) {
        guard let interfaceController else { return }
        let ok = CPAlertAction(title: "OK", style: .cancel) { [weak interfaceController] _ in
            interfaceController?.dismissTemplate(animated: true, completion: nil)
        }
        let alert = CPAlertTemplate(titleVariants: [title], actions: [ok])
        interfaceController.presentTemplate(alert, animated: true) { success, error in
            guard !success else { return }
            CarPlayLog.error(
                "presentTemplate(Alert) failed: \(error?.localizedDescription ?? "unknown error")"
            )
        }
    }

    /// Artists, playlists, albums, and songs matching `query`, whatever its capitals and
    /// accents, as on the phone's Search screen. Snapshot is taken on the background actor
    /// so the CarPlay main actor never holds live SwiftData models.
    func searchResultSections(query: String) async -> [CPListSection] {
        let trimmed = query.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else { return [] }
        return makeSearchResultSections(await fetchSearchSnapshot(query: trimmed))
    }

    /// Reports whether CarPlay actually presented the list, so a caller can fall back
    /// to an in-place update instead of leaving the screen unchanged.
    @discardableResult
    func pushSearchResults(query: String) async -> Bool {
        let trimmed = query.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else { return false }
        let sections = await searchResultSections(query: trimmed)
        let template = withNowPlayingButton(CPListTemplate(title: trimmed, sections: sections))
        guard let interfaceController else {
            CarPlayLog.error("pushSearchResults(\(trimmed)) dropped: no interface controller")
            return false
        }
        // A voice search arrives while Siri still owns the screen, and CarPlay
        // rejects a push underneath that overlay. Retry until it clears rather
        // than dropping the results on the first refusal.
        for attempt in 1...8 {
            let depth = interfaceController.templates.count
            let pushed = await withCheckedContinuation { continuation in
                interfaceController.pushTemplate(template, animated: true) { success, error in
                    if !success {
                        CarPlayLog.error(
                            "pushSearchResults(\(trimmed)) attempt \(attempt) failed at depth \(depth): \(error?.localizedDescription ?? "unknown error")"
                        )
                    }
                    continuation.resume(returning: success)
                }
            }
            if pushed {
                CarPlayLog.notice("pushSearchResults(\(trimmed)) presented on attempt \(attempt)")
                return true
            }
            try? await Task.sleep(for: .milliseconds(600))
        }
        CarPlayLog.error("pushSearchResults(\(trimmed)) gave up after 8 attempts")
        return false
    }

    private func fetchSearchSnapshot(query: String) async -> CarPlaySearchSnapshot {
        await AlbumExplicitTrackSync.backfillIfNeeded()
        guard isSignedIn else {
            return CarPlaySearchSnapshot()
        }
        let cap = itemCap
        let artistCap = min(12, cap)
        let playlistCap = min(12, cap)
        let albumCap = min(20, cap)
        let filter = LibraryScope.current
        let hidesExplicit = SettingsStore.shared.hideExplicitSongs
        do {
            return try await PersistentStorage.shared.backgroundActor.perform { context in
                let artists = try filter.fetch(
                    FetchDescriptor<Artist>(
                        predicate: #Predicate { $0.name.localizedStandardContains(query) },
                        sortBy: [SortDescriptor(\Artist.sortName)]
                    ),
                    in: context
                )
                    .prefix(artistCap)
                    .map {
                        CarPlaySearchHit(
                            compoundRemoteId: $0.compoundRemoteId,
                            title: $0.name,
                            subtitle: "Artist",
                            artworkToken: $0.coverID
                        )
                    }

                let playlists = try filter.fetch(
                    FetchDescriptor<Playlist>(
                        predicate: #Predicate { $0.name.localizedStandardContains(query) },
                        sortBy: [SortDescriptor(\Playlist.sortName)]
                    ),
                    in: context
                )
                    .prefix(min(playlistCap, max(0, cap - artists.count)))
                    .map {
                        CarPlaySearchHit(
                            compoundRemoteId: $0.compoundRemoteId,
                            title: $0.name,
                            subtitle: "\($0.songCount) songs",
                            artworkToken: $0.displayCoverID
                        )
                    }

                let remaining = max(0, cap - artists.count - playlists.count)
                let albums = try filter.fetch(
                    FetchDescriptor<Album>(
                        predicate: #Predicate { album in
                            album.title.localizedStandardContains(query)
                                || album.artistName?.localizedStandardContains(query) == true
                        },
                        sortBy: [SortDescriptor(\Album.sortTitle)]
                    ),
                    in: context
                )
                    .prefix(min(albumCap, remaining))
                    .map { album in
                        CarPlaySearchHit(
                            compoundRemoteId: album.compoundRemoteId,
                            title: album.title,
                            subtitle: carPlayArtistDetail(
                                album.displayArtist,
                                isExplicit: album.hasExplicitTrack
                            ),
                            artworkToken: album.coverID
                        )
                    }

                let songCap = max(0, remaining - albums.count)
                let songs = try filter.fetch(
                    FetchDescriptor<Song>(
                        predicate: #Predicate { song in
                            song.title.localizedStandardContains(query)
                                || song.artistName?.localizedStandardContains(query) == true
                        },
                        sortBy: [SortDescriptor(\Song.sortTitle)]
                    ),
                    in: context
                )
                    .filter { !hidesExplicit || !$0.isLyricsExplicit }
                    .prefix(songCap)
                    .map { song in
                        CarPlaySearchSongHit(
                            title: song.title,
                            subtitle: song.displayArtist,
                            artworkToken: song.displayCoverID,
                            queueItem: QueueItem.from(song)
                        )
                    }

                return CarPlaySearchSnapshot(
                    artists: Array(artists),
                    playlists: Array(playlists),
                    albums: Array(albums),
                    songs: Array(songs)
                )
            }
        } catch {
            return CarPlaySearchSnapshot()
        }
    }

    private func makeSearchResultSections(_ snapshot: CarPlaySearchSnapshot) -> [CPListSection] {
        var sections: [CPListSection] = []
        if !snapshot.artists.isEmpty {
            let items = snapshot.artists.map { hit in
                searchResultItem(
                    hit: hit,
                    kind: .artist,
                    play: { catalog in await catalog.playArtist(compoundRemoteId: hit.compoundRemoteId) }
                )
            }
            sections.append(CPListSection(items: items, header: "Artists", sectionIndexTitle: nil))
        }
        if !snapshot.playlists.isEmpty {
            let items = snapshot.playlists.map { hit in
                searchResultItem(
                    hit: hit,
                    kind: .playlist,
                    play: { catalog in await catalog.playPlaylist(compoundRemoteId: hit.compoundRemoteId) }
                )
            }
            sections.append(CPListSection(items: items, header: "Playlists", sectionIndexTitle: nil))
        }
        if !snapshot.albums.isEmpty {
            let items = snapshot.albums.map { hit in
                searchResultItem(
                    hit: hit,
                    kind: .album,
                    play: { catalog in await catalog.playAlbum(compoundRemoteId: hit.compoundRemoteId) }
                )
            }
            sections.append(CPListSection(items: items, header: "Albums", sectionIndexTitle: nil))
        }
        if !snapshot.songs.isEmpty {
            let queue = snapshot.songs.map(\.queueItem)
            let items = snapshot.songs.enumerated().map { index, hit in
                let item = CPListItem(
                    text: hit.title,
                    detailText: Self.artistDetail(hit.subtitle, isExplicit: hit.queueItem.isLyricsExplicit)
                )
                item.handler = { [weak self] _, completion in
                    completion()
                    Task { @MainActor in
                        self?.play(queue, startAt: index, origin: .song(hit.title))
                    }
                }
                applyListArtwork(item, token: hit.artworkToken, kind: .album)
                return item
            }
            sections.append(CPListSection(items: items, header: "Songs", sectionIndexTitle: nil))
        }
        if sections.isEmpty {
            return [CPListSection(items: [emptyItem()])]
        }
        return sections
    }

    private func searchResultItem(
        hit: CarPlaySearchHit,
        kind: ArtworkKind,
        play: @escaping @MainActor (CarPlayCatalog) async -> Void
    ) -> CPListItem {
        let item = CPListItem(text: hit.title, detailText: hit.subtitle)
        // CarPlay shows a spinner on the row until `completion`.
        item.handler = { [weak self] _, completion in
            Task { @MainActor in
                if let self { await play(self) }
                completion()
            }
        }
        applyListArtwork(item, token: hit.artworkToken, kind: kind)
        return item
    }

    func playPodcast(compoundRemoteId: String) async {
        let request = nextPlayRequest()
        guard let podcast = try? catalogRepository().fetchPodcast(compoundRemoteId: compoundRemoteId) else { return }
        _ = start(await CollectionSongs.queueItems(of: podcast), request: request, origin: nil)
    }

    func play(_ items: [QueueItem], startAt index: Int = 0, shuffle: ShuffleMode? = nil, origin: QueueOrigin? = nil) {
        guard !items.isEmpty else { return }
        playRequest += 1
        // Show Now Playing up front. `player.play` only returns once the first item is
        // buffered, so awaiting it leaves the tap looking like it did nothing on a cold
        // cache — and leaves Now Playing unreachable entirely if the load stalls.
        // Seed the info center from the tapped item so the template has a title, artist
        // and duration to draw before the player has resolved anything; the real payload
        // (and artwork) lands as soon as playback starts.
        let seed = items.indices.contains(index) ? items[index] : items[0]
        VerodromeKit.shared.nowPlayingHandler.update(
            item: seed,
            isPlaying: true,
            elapsed: 0,
            duration: seed.duration
        )
        onDidStartPlayback?()
        Task {
            // Home is on screen before a cold launch has got as far as the player.
            await LibraryStartup.ensureStarted()
            await VerodromeKit.shared.player?.play(
                items: items,
                startAt: index,
                shuffle: shuffle,
                origin: origin
            )
        }
    }

    func shuffleAll() async {
        let request = nextPlayRequest()
        let batch = await ShuffleAll.firstBatch()
        _ = start(batch.items, request: request, origin: batch.origin)
    }

    // MARK: - Fetch helpers

    private func newestAlbums() -> [Album] {
        guard isSignedIn else { return [] }
        return (try? catalogRepository().fetchNewestAlbums(in: LibraryScope.current)) ?? []
    }

    private func someAlbums(_ count: Int) -> [Album] {
        guard isSignedIn else { return [] }
        var descriptor = FetchDescriptor<Album>(sortBy: [SortDescriptor(\.sortTitle)])
        descriptor.fetchLimit = count
        return (try? LibraryScope.current.fetch(descriptor, in: catalogRepository().context)) ?? []
    }

    private func recentsItems() -> [CPListItem] {
        resolvedRecents().map { item in
            let row = CPListItem(text: item.title, detailText: item.subtitle)
            let id = item.compoundRemoteId
            let token = item.artworkToken
            let kind = item.kind
            row.handler = { [weak self] _, completion in
                Task { @MainActor in
                    switch kind {
                    case .album:
                        await self?.playAlbum(compoundRemoteId: id)
                    case .playlist:
                        await self?.playPlaylist(compoundRemoteId: id)
                    }
                    completion()
                }
            }
            applyListArtwork(row, token: token, kind: item.artworkKind)
            return row
        }
    }

    private func resolvedRecents() -> [ResolvedRecent] {
        RecentQueueStore.shared.reload()
        let repo = catalogRepository()
        var items: [ResolvedRecent] = []
        items.reserveCapacity(min(RecentQueueStore.limit, RecentQueueStore.shared.entries.count))
        for entry in RecentQueueStore.shared.entries {
            switch entry.kind {
            case .album:
                guard let album = try? repo.fetchAlbum(compoundRemoteId: entry.compoundRemoteId) else {
                    continue
                }
                items.append(ResolvedRecent(album: album))
            case .playlist:
                guard let playlist = try? repo.fetchPlaylist(compoundRemoteId: entry.compoundRemoteId) else {
                    continue
                }
                items.append(ResolvedRecent(playlist: playlist))
            }
        }
        return items
    }

    private func albumItems(_ albums: [Album]) -> [CPListItem] {
        albums.prefix(itemCap).map { album in
            let item = CPListItem(
                text: album.title,
                detailText: Self.artistDetail(
                    album.artistName ?? album.artist?.name,
                    isExplicit: album.hasExplicitTrack
                )
            )
            let albumID = album.compoundRemoteId
            let token = album.coverID
            item.handler = { [weak self] _, completion in
                Task { @MainActor in
                    await self?.playAlbum(compoundRemoteId: albumID)
                    completion()
                }
            }
            applyListArtwork(item, token: token, kind: .album)
            return item
        }
    }

    private func songItems(_ songs: [Song], among all: [Song]) -> [CPListItem] {
        guard !songs.isEmpty else {
            return [emptyItem()]
        }
        return songs.prefix(itemCap).map { song in
            let item = CPListItem(
                text: song.title,
                detailText: Self.artistDetail(
                    song.artistName ?? song.artist?.name,
                    isExplicit: song.isLyricsExplicit
                )
            )
            let songID = song.compoundRemoteId
            let token = song.displayCoverID
            item.handler = { [weak self] _, completion in
                Task { @MainActor in
                    self?.playSong(compoundRemoteId: songID, among: all)
                    completion()
                }
            }
            applyListArtwork(item, token: token, kind: .album)
            return item
        }
    }

    /// Always attach a square so rows without art keep the same leading inset
    /// as rows with covers. A cache miss still shows the placeholder first.
    func applyListArtwork(_ item: CPListItem, token: String?, kind: ArtworkKind) {
        item.setImage(CarPlayArtwork.cachedOrPlaceholder(token: token, size: ArtworkPixelSize.thumbnail))
        guard CarPlayArtwork.cachedImage(token: token, size: ArtworkPixelSize.thumbnail) == nil,
              let token, !token.isEmpty else { return }
        Task {
            if let image = await CarPlayArtwork.load(token: token, kind: kind) {
                item.setImage(image)
            }
        }
    }

    // MARK: - Lists

    private func listTemplate(title: String, items: [CPListItem], showsNowPlayingButton: Bool = true) -> CPListTemplate {
        let rows = items.isEmpty ? [emptyItem()] : items
        let template = CPListTemplate(title: title, sections: [CPListSection(items: rows)])
        // Queue is pushed on top of Now Playing, so the back button already returns
        // to the player. A trailing Now Playing control would be a second exit.
        guard showsNowPlayingButton else { return template }
        return withNowPlayingButton(template)
    }

    private static func truncated(_ text: String?, limit: Int = 24) -> String? {
        guard let text else { return nil }
        let trimmed = text.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else { return nil }
        guard trimmed.count > limit else { return trimmed }
        return String(trimmed.prefix(limit - 1)) + "…"
    }

    /// Only pushed templates get this: they own a real navigation bar. Tab roots are
    /// drawn under the tab strip; the Now Playing control there is drawn by CarPlay
    /// itself while audio is playing (≤4 tabs).
    @discardableResult
    func withNowPlayingButton(_ template: CPListTemplate) -> CPListTemplate {
        let button = CPBarButton(image: CarPlayArtwork.barSymbol("waveform")) { [weak self] _ in
            self?.onOpenNowPlaying?()
        }
        button.buttonStyle = .rounded
        template.trailingNavigationBarButtons = [button]
        return template
    }

    func pushList(title: String, items: [CPListItem], showsNowPlayingButton: Bool = true) {
        push(listTemplate(title: title, items: items, showsNowPlayingButton: showsNowPlayingButton), title: title)
    }

    func push(_ template: CPListTemplate, title: String) {
        guard let interfaceController else {
            CarPlayLog.error("push(\(title)) dropped: no interface controller")
            return
        }
        let depth = interfaceController.templates.count
        interfaceController.pushTemplate(template, animated: true) { success, error in
            guard !success else { return }
            CarPlayLog.error(
                "push(\(title)) failed at depth \(depth): \(error?.localizedDescription ?? "unknown error")"
            )
        }
    }

    func pushEmpty(title: String) {
        pushList(title: title, items: [emptyItem()])
    }

    func emptyItem() -> CPListItem {
        let item = CPListItem(text: "Nothing here yet", detailText: nil)
        item.handler = { _, completion in completion() }
        return item
    }

    /// CarPlay list rows can't host `ExplicitBadge`, so the letter leads the artist line.
    private static func artistDetail(_ artist: String?, isExplicit: Bool) -> String? {
        carPlayArtistDetail(artist, isExplicit: isExplicit)
    }
}

/// CarPlay list rows can't host `ExplicitBadge`, so the letter leads the artist line.
/// File-level so album search snapshots can format it off the main actor.
func carPlayArtistDetail(_ artist: String?, isExplicit: Bool) -> String? {
    let name = artist?.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
    if isExplicit {
        return name.isEmpty ? "E" : "E  \(name)"
    }
    return name.isEmpty ? nil : name
}

private struct CarPlaySearchHit: Sendable {
    let compoundRemoteId: String
    let title: String
    let subtitle: String?
    let artworkToken: String?
}

private struct CarPlaySearchSongHit: Sendable {
    let title: String
    let subtitle: String?
    let artworkToken: String?
    let queueItem: QueueItem
}

private struct CarPlaySearchSnapshot: Sendable {
    var artists: [CarPlaySearchHit] = []
    var playlists: [CarPlaySearchHit] = []
    var albums: [CarPlaySearchHit] = []
    var songs: [CarPlaySearchSongHit] = []
}

private struct ResolvedRecent {
    let kind: RecentQueueKind
    let compoundRemoteId: String
    let title: String
    let subtitle: String?
    let artworkToken: String?

    var id: String { "\(kind.rawValue)|\(compoundRemoteId)" }

    var artworkKind: ArtworkKind {
        switch kind {
        case .album: .album
        case .playlist: .playlist
        }
    }

    init(
        kind: RecentQueueKind,
        compoundRemoteId: String,
        title: String,
        subtitle: String?,
        artworkToken: String?
    ) {
        self.kind = kind
        self.compoundRemoteId = compoundRemoteId
        self.title = title
        self.subtitle = subtitle
        self.artworkToken = artworkToken
    }

    init(album: Album) {
        self.init(
            kind: .album,
            compoundRemoteId: album.compoundRemoteId,
            title: album.title,
            subtitle: carPlayArtistDetail(
                album.artistName ?? album.artist?.name,
                isExplicit: album.hasExplicitTrack
            ),
            artworkToken: album.coverID
        )
    }

    init(playlist: Playlist) {
        self.init(
            kind: .playlist,
            compoundRemoteId: playlist.compoundRemoteId,
            title: playlist.name,
            subtitle: Self.artistLine(from: playlist),
            artworkToken: playlist.displayCoverID
        )
    }

    static func artistLine(from playlist: Playlist) -> String? {
        var names: [String] = []
        var seen = Set<String>()
        for item in playlist.items.sorted(by: { $0.order < $1.order }) {
            let name = (item.song?.artistName ?? item.song?.artist?.name)?
                .trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
            guard !name.isEmpty else { continue }
            let key = name.folding(options: [.caseInsensitive, .diacriticInsensitive], locale: .current)
            guard seen.insert(key).inserted else { continue }
            names.append(name)
            if names.count == 3 { break }
        }
        guard !names.isEmpty else { return nil }
        return names.joined(separator: ", ")
    }
}
