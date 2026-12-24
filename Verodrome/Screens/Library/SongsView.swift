import SwiftUI
import SwiftData
import UIKit
import VerodromeKit

struct SongsView: View {
    @EnvironmentObject private var settings: SettingsStore
    @EnvironmentObject private var themeManager: ThemeManager
    @EnvironmentObject private var nowPlaying: NowPlayingModel
    @EnvironmentObject private var player: PlayerViewModel
    @EnvironmentObject private var librarySync: LibrarySyncCoordinator
    @EnvironmentObject private var shuffle: ShuffleAllCoordinator
    @EnvironmentObject private var router: AppRouter
    @Environment(\.modelContext) private var modelContext
    @Environment(\.horizontalSizeClass) private var horizontalSizeClass
    @ObservedObject private var downloadCenter = DownloadCenter.shared

    @State private var searchText = ""
    @State private var debouncedSearch = ""
    @State private var selectedAlbumId: String?
    @State private var selectedArtistId: String?
    @State private var playlistTarget: Song?
    /// Set once the screen is up, which lets the filter field leave on scroll.
    @State private var isFilterFree = false
    @State private var model = LibraryListModel<LibrarySongRowSnapshot>(cacheKey: "songs") { request in
        await SongsView.fetchPage(request)
    }

    private var sort: LibrarySortOption { settings.librarySort.songs }
    private var downloadedOnly: Bool { settings.songsDownloadedOnly }
    private var hideExplicit: Bool { settings.hideExplicitSongs }

    /// Under the title on a narrow screen. A field that is always out never leaves, and one
    /// that may leave starts out hidden: opening with the first and moving on to the second
    /// shows the filter from the start and still lets it go with the large title.
    ///
    /// A wide screen has room for it in the toolbar, where the other lists have theirs.
    private var filterPlacement: SearchFieldPlacement {
        guard horizontalSizeClass != .regular else { return .automatic }
        return .navigationBarDrawer(displayMode: isFilterFree ? .automatic : .always)
    }

    var body: some View {
        // The table has to be the screen's own content, with nothing stacked above it:
        // the navigation bar only follows a list that reaches up to it, and without one
        // to follow the large title never moves into the bar.
        IndexedEntityTableView(
            sections: model.sections,
            playingId: nowPlaying.currentItem?.playableId,
            isPartial: model.isPartial,
            isSectioned: model.isSectioned,
            placeholderIndexTitles: sort.isAlphabetical
                ? AlphabetSectioning.sectionOrder(for: sort)
                : [],
            onSelect: play,
            // Same actions as the queue row ellipsis menu.
            makeContextMenu: songContextMenu(for:),
            header: AnyView(
                LibraryShuffleCountBar(
                    count: model.rowCount,
                    noun: "song",
                    isDownloadedOnly: downloadedOnly,
                    tint: themeManager.accentColor,
                    // Head page reports only its own row count until the full fetch lands.
                    isCountProvisional: model.isPartial,
                    isShuffleBusy: shuffle.isStarting,
                    // Downloaded-only has a local walk of its own; a typed filter is
                    // still a selection no random source can reproduce.
                    isShuffleDisabled: !searchText.isEmpty,
                    onShuffle: shuffleAll
                )
            ),
            onDidAppear: { isFilterFree = true }
        )
        .reachingUnderNavigationBar()
        .verodromeScreenBackground()
        .navigationTitle("Songs")
        .searchable(text: $searchText, placement: filterPlacement, prompt: "Filter songs")
        .navigationDestination(item: $selectedAlbumId) { AlbumDetailView(albumID: $0) }
        .navigationDestination(item: $selectedArtistId) { ArtistDetailView(artistID: $0) }
        .sheet(item: $playlistTarget) { song in
            PlaylistSelectorView { playlist in
                Task {
                    try? await LibraryActions.shared.addSongs([song], to: playlist)
                    ActionToast.addedToPlaylist(playlist.name)
                }
            }
        }
        .debouncedSearch(text: $searchText) { newValue in
            debouncedSearch = newValue
        }
        .toolbar {
            ToolbarItem(placement: .topBarTrailing) {
                LibrarySortMenu(
                    selection: $settings.librarySort.songs,
                    options: LibrarySortOption.songOptions,
                    downloadedOnly: $settings.songsDownloadedOnly
                )
            }
        }
        .perfAppear(
            "Songs",
            details: "rows=\(model.rowCount) search=\(searchText.isEmpty ? "off" : "on") downloadedOnly=\(downloadedOnly) hideExplicit=\(hideExplicit)"
        )
        .task(id: LibraryReloadKey(
            search: debouncedSearch,
            sort: sort,
            isSyncing: librarySync.isSyncing,
            downloadedOnly: downloadedOnly,
            hideExplicit: hideExplicit
        )) {
            await model.load(
                search: debouncedSearch,
                sort: sort,
                downloadedOnly: downloadedOnly,
                hideExplicit: hideExplicit
            )
        }
        .refreshable {
            await model.load(
                search: debouncedSearch,
                sort: sort,
                downloadedOnly: downloadedOnly,
                hideExplicit: hideExplicit
            )
        }
    }

    /// Mirrors `QueueRowMenu` so a long-press here offers the same choices as the
    /// queue's trailing ellipsis.
    private func songContextMenu(for item: LibrarySongRowSnapshot) -> UIMenu? {
        let song = resolveSong(compoundRemoteId: item.id)
        let status = downloadCenter.status(
            for: item.remoteId,
            isDownloaded: song?.isDownloadedLocally ?? false
        )

        var primary: [UIMenuElement] = []
        primary.append(UIAction(
            title: song?.isFavorite == true ? "Unlike" : "Like",
            image: UIImage(systemName: song?.isFavorite == true ? "heart.slash" : "heart"),
            attributes: song == nil ? .disabled : []
        ) { _ in
            guard let song else { return }
            Task { await ActionToast.toggleFavorite(song: song) }
        })
        primary.append(SongMenuItems.rate(for: song))
        primary.append(UIAction(
            title: "Add to Queue",
            image: UIImage(systemName: "text.append")
        ) { [player] _ in
            player.addToQueueTemporarily([item.queueItem])
        })
        primary.append(UIAction(
            title: "Start Radio",
            image: UIImage(systemName: "dot.radiowaves.left.and.right"),
            attributes: player.isStartingRadio ? .disabled : []
        ) { [player, router] _ in
            Task { await ActionToast.startRadio(seed: item.queueItem, player: player, router: router) }
        })
        primary.append(UIAction(
            title: "Share",
            image: UIImage(systemName: "square.and.arrow.up")
        ) { _ in
            presentNowPlayingShare(item: item.queueItem)
        })

        var secondary: [UIMenuElement] = []
        if let albumId = song?.album?.compoundRemoteId {
            secondary.append(UIAction(
                title: "Go to Album",
                image: UIImage(systemName: "square.stack")
            ) { _ in
                selectedAlbumId = albumId
            })
        }
        if let artistId = song?.artist?.compoundRemoteId {
            secondary.append(UIAction(
                title: "Go to Artist",
                image: UIImage(systemName: "person.fill")
            ) { _ in
                selectedArtistId = artistId
            })
        }
        secondary.append(UIAction(
            title: "Add to Playlist",
            image: UIImage(systemName: "text.badge.plus"),
            attributes: song == nil ? .disabled : []
        ) { _ in
            playlistTarget = song
        })
        secondary.append(UIAction(
            title: downloadActionTitle(for: status),
            image: UIImage(systemName: downloadActionSymbol(for: status)),
            attributes: song == nil ? .disabled : []
        ) { _ in
            guard let song else { return }
            Task { await LibraryActions.shared.downloadOrCancel(song: song) }
        })

        return UIMenu(children: [
            UIMenu(options: .displayInline, children: primary),
            UIMenu(options: .displayInline, children: secondary)
        ])
    }

    private func downloadActionTitle(for status: DownloadStatus) -> String {
        switch status {
        case .pending, .downloading: return "Cancel Download"
        case .waiting: return "Download Now"
        case .downloaded: return "Remove Download"
        case .failed: return "Retry Download"
        case .none, .partial, .cached: return "Download"
        }
    }

    private func downloadActionSymbol(for status: DownloadStatus) -> String {
        switch status {
        case .pending, .downloading: return "stop.circle"
        case .downloaded: return "arrow.down.circle.fill"
        case .failed: return "exclamationmark.circle"
        case .none, .waiting, .partial, .cached: return "arrow.down.circle"
        }
    }

    private func shuffleAll() {
        // Only on success — raising an empty player would be a worse answer than the
        // button simply not having worked.
        Task {
            let started = downloadedOnly
                ? await shuffle.shuffleDownloaded()
                : await shuffle.shuffleAll()
            if started { router.openPlayer() }
        }
    }

    private func play(item: LibrarySongRowSnapshot, allItems: [LibrarySongRowSnapshot]) {
        PlayTrace.begin("SongsView track tap", details: "song=\(item.title)")
        guard let start = allItems.firstIndex(where: { $0.id == item.id }) else {
            PlayTrace.error("song not found in rows")
            return
        }
        let end = min(start + 40, allItems.count)
        PlayTrace.mark("mapping window QueueItems", details: "start=\(start) end=\(end)")
        let items = allItems[start..<end].map(\.queueItem)
        PlayTrace.mark("calling player.play", details: "count=\(items.count)")
        // Explicitly unshuffled, so shuffle left on from an album or playlist doesn't
        // follow the user here and randomise the tracks queued behind the one they
        // tapped. Picking a song out of a list is a request for that song, then the ones
        // after it.
        player.play(items: items, startAt: 0, shuffle: false, origin: .song(item.title))

        // Only unfiltered, for the same reason Shuffle All disables while a filter is
        // typed or downloaded-only is on: the rows on screen are then the user's own
        // selection, and no backend's random endpoint can reproduce it.
        if searchText.isEmpty, !downloadedOnly, let first = items.first {
            shuffle.trackSongsLibrary(seededBy: first)
        }
    }

    private func resolveSong(compoundRemoteId: String) -> Song? {
        let id = compoundRemoteId
        var descriptor = FetchDescriptor<Song>(
            predicate: #Predicate<Song> { $0.compoundRemoteId == id }
        )
        descriptor.fetchLimit = 1
        return try? modelContext.fetch(descriptor).first
    }

    /// Fetch + map + section off the main actor so opening Songs stays responsive.
    private static func fetchPage(_ request: LibraryFetchRequest) async -> LibraryListPage<LibrarySongRowSnapshot> {
        do {
            return try await PersistentStorage.shared.backgroundActor.perform { context in
                let t0 = CFAbsoluteTimeGetCurrent()
                let songs = try LibraryFetch.rows(
                    context,
                    sortBy: sortDescriptors(for: request.sort),
                    limit: request.limit,
                    matching: predicate(for: request)
                )
                let fetchMs = Int(((CFAbsoluteTimeGetCurrent() - t0) * 1000).rounded())

                let t1 = CFAbsoluteTimeGetCurrent()
                let snapshots = songs.map { LibrarySongRowSnapshot(song: $0, sort: request.sort) }
                let mapMs = Int(((CFAbsoluteTimeGetCurrent() - t1) * 1000).rounded())

                let t2 = CFAbsoluteTimeGetCurrent()
                let sections = AlphabetSectioning.sections(snapshots, sort: request.sort)
                let sectionMs = Int(((CFAbsoluteTimeGetCurrent() - t2) * 1000).rounded())

                PerfTrace.event(
                    "Songs.backgroundBreakdown",
                    details: "fetch=\(fetchMs)ms map=\(mapMs)ms section=\(sectionMs)ms rows=\(snapshots.count) limit=\(request.limit.map(String.init) ?? "none")"
                )
                return LibraryListPage(sections: sections, count: snapshots.count)
            }
        } catch {
            PerfTrace.event("Songs.backgroundFetch.failed", details: error.localizedDescription)
            return .empty
        }
    }

    /// Secondary title sort so equal durations, ratings and play counts stay alphabetical
    /// instead of coming back in whatever order the store happens to produce.
    private static func sortDescriptors(for sort: LibrarySortOption) -> [SortDescriptor<Song>] {
        switch sort {
        case .titleAZ, .titleZA, .titleSymbolsFirst, .smartPlaylistsFirst, .recentlyAdded, .oldestAdded, .random:
            [SortDescriptor(\Song.sortTitle, order: sort.sortsTitleDescending ? .reverse : .forward)]
        case .durationLongest:
            [SortDescriptor(\Song.playDuration, order: .reverse), SortDescriptor(\Song.sortTitle)]
        case .durationShortest:
            [SortDescriptor(\Song.playDuration), SortDescriptor(\Song.sortTitle)]
        case .ratingHighest:
            [SortDescriptor(\Song.rating, order: .reverse), SortDescriptor(\Song.sortTitle)]
        case .playsMost:
            [SortDescriptor(\Song.playCount, order: .reverse), SortDescriptor(\Song.sortTitle)]
        }
    }

    /// A head pass filters to the leading section group instead of the search text; the
    /// two never overlap because head passes only run while the search is empty.
    ///
    /// The letter range is bounded to ASCII because `sortTitle` is case-folded, and
    /// anything folding above "z" sections as "?" and renders with the symbols.
    ///
    /// Downloaded-only is `relFilePath != nil` — the same signal `isDownloadedLocally`
    /// uses — and is folded into every branch so CoreData still gets a single
    /// translatable predicate.
    private static func predicate(for request: LibraryFetchRequest) -> Predicate<Song>? {
        let downloadedOnly = request.downloadedOnly
        let hideExplicit = request.hideExplicit
        let search = request.search
        let explicitRaw = LyricsExplicitStatus.explicit.rawValue

        if request.isHeadPass {
            guard request.sort.isAlphabetical else {
                return filtersOnlyPredicate(downloadedOnly: downloadedOnly, hideExplicit: hideExplicit, explicitRaw: explicitRaw)
            }
            if request.sort.showsSymbolsFirst {
                return headSymbolsPredicate(
                    downloadedOnly: downloadedOnly,
                    hideExplicit: hideExplicit,
                    explicitRaw: explicitRaw
                )
            }
            return headLettersPredicate(
                downloadedOnly: downloadedOnly,
                hideExplicit: hideExplicit,
                explicitRaw: explicitRaw
            )
        }

        if search.isEmpty {
            return filtersOnlyPredicate(downloadedOnly: downloadedOnly, hideExplicit: hideExplicit, explicitRaw: explicitRaw)
        }
        return searchPredicate(
            search,
            downloadedOnly: downloadedOnly,
            hideExplicit: hideExplicit,
            explicitRaw: explicitRaw
        )
    }

    private static func filtersOnlyPredicate(
        downloadedOnly: Bool,
        hideExplicit: Bool,
        explicitRaw: Int
    ) -> Predicate<Song>? {
        if downloadedOnly, hideExplicit {
            return #Predicate<Song> { $0.relFilePath != nil && $0.lyricsExplicitStatusRaw != explicitRaw }
        }
        if downloadedOnly {
            return #Predicate<Song> { $0.relFilePath != nil }
        }
        if hideExplicit {
            return #Predicate<Song> { $0.lyricsExplicitStatusRaw != explicitRaw }
        }
        return nil
    }

    private static func headSymbolsPredicate(
        downloadedOnly: Bool,
        hideExplicit: Bool,
        explicitRaw: Int
    ) -> Predicate<Song> {
        if downloadedOnly, hideExplicit {
            return #Predicate<Song> {
                $0.sortTitle < "a" && $0.relFilePath != nil && $0.lyricsExplicitStatusRaw != explicitRaw
            }
        }
        if downloadedOnly {
            return #Predicate<Song> { $0.sortTitle < "a" && $0.relFilePath != nil }
        }
        if hideExplicit {
            return #Predicate<Song> { $0.sortTitle < "a" && $0.lyricsExplicitStatusRaw != explicitRaw }
        }
        return #Predicate<Song> { $0.sortTitle < "a" }
    }

    private static func headLettersPredicate(
        downloadedOnly: Bool,
        hideExplicit: Bool,
        explicitRaw: Int
    ) -> Predicate<Song> {
        if downloadedOnly, hideExplicit {
            return #Predicate<Song> {
                $0.sortTitle >= "a" && $0.sortTitle < "{"
                    && $0.relFilePath != nil
                    && $0.lyricsExplicitStatusRaw != explicitRaw
            }
        }
        if downloadedOnly {
            return #Predicate<Song> { $0.sortTitle >= "a" && $0.sortTitle < "{" && $0.relFilePath != nil }
        }
        if hideExplicit {
            return #Predicate<Song> { $0.sortTitle >= "a" && $0.sortTitle < "{" && $0.lyricsExplicitStatusRaw != explicitRaw }
        }
        return #Predicate<Song> { $0.sortTitle >= "a" && $0.sortTitle < "{" }
    }

    private static func searchPredicate(
        _ search: String,
        downloadedOnly: Bool,
        hideExplicit: Bool,
        explicitRaw: Int
    ) -> Predicate<Song> {
        if downloadedOnly, hideExplicit {
            return #Predicate<Song> { song in
                song.relFilePath != nil
                    && song.lyricsExplicitStatusRaw != explicitRaw
                    && (song.title.localizedStandardContains(search)
                        || song.artistName?.localizedStandardContains(search) == true
                        || song.albumTitle?.localizedStandardContains(search) == true)
            }
        }
        if downloadedOnly {
            return #Predicate<Song> { song in
                song.relFilePath != nil
                    && (song.title.localizedStandardContains(search)
                        || song.artistName?.localizedStandardContains(search) == true
                        || song.albumTitle?.localizedStandardContains(search) == true)
            }
        }
        if hideExplicit {
            return #Predicate<Song> { song in
                song.lyricsExplicitStatusRaw != explicitRaw
                    && (song.title.localizedStandardContains(search)
                        || song.artistName?.localizedStandardContains(search) == true
                        || song.albumTitle?.localizedStandardContains(search) == true)
            }
        }
        return #Predicate<Song> { song in
            song.title.localizedStandardContains(search)
                || song.artistName?.localizedStandardContains(search) == true
                || song.albumTitle?.localizedStandardContains(search) == true
        }
    }
}
