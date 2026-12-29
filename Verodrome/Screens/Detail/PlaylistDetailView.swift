import SwiftUI
import SwiftData
import VerodromeKit

struct PlaylistDetailView: View {
    let playlistID: String
    @Query private var playlists: [Playlist]
    @EnvironmentObject private var nowPlaying: NowPlayingModel
    @EnvironmentObject private var player: PlayerViewModel
    @EnvironmentObject private var router: AppRouter
    @EnvironmentObject private var settings: SettingsStore
    @ObservedObject private var downloadCenter = DownloadCenter.shared
    @Environment(\.colorScheme) private var colorScheme

    /// Stable row ids so a playlist can hold the same song twice without ForEach collisions.
    /// Always the playlist's own order: removing and reordering address the server by
    /// position in it.
    @State private var entries: [PlaylistRowItem] = []
    /// The playlist as last loaded into `entries`. Edits are sent along with it, because the
    /// playlist can have changed since: from the player, or on another device.
    @State private var loadedSongs: [Song] = []
    /// `entries` in the chosen sort. Kept alongside rather than computed, since this
    /// screen redraws on every download progress tick.
    @State private var displayedEntries: [PlaylistRowItem] = []
    @State private var searchText = ""
    /// True once the in-header filter row has scrolled under the nav.
    @State private var isFilterOffScreen = false
    @State private var showPlaylistSelector = false
    @State private var showRename = false
    @State private var artworkTint: ArtworkTint?
    @State private var editMode: EditMode = .inactive
    @State private var selection: Set<PlaylistRowItem.ID> = []
    /// The order dragged into place that hasn't been sent yet. Only a drag sets this. Leaving
    /// the screen used to send whatever it showed, which put back an outdated playlist.
    @State private var unsentOrder: [Song]?
    @State private var reorderTask: Task<Void, Never>?
    /// The edit sent last. The next one waits for it: both backends reorder by clearing the
    /// playlist and adding everything again, which nothing else may come in between of.
    @State private var lastEdit: Task<Void, Never>?
    @State private var editsUnderWay = 0
    @State private var needsReload = false
    @State private var refreshTask: Task<Void, Never>?
    @State private var isMutating = false
    /// False until the open-sync finishes, so an empty playlist can say "No Songs"
    /// instead of spinning on "Loading songs…".
    @State private var hasFinishedLoadingSongs = false

    init(playlistID: String) {
        self.playlistID = playlistID
        _playlists = Query(filter: #Predicate<Playlist> { $0.compoundRemoteId == playlistID })
    }

    /// Same fill as the Play button — colors the back chevron the way the album screen does.
    private var navigationTint: Color {
        (artworkTint ?? ArtworkTint(hue: 0, saturation: 0)).primaryButtonFill(for: colorScheme)
    }

    private var songs: [Song] { entries.map(\.song) }

    /// What playback and the options menu work from — the order on screen.
    private var displayedSongs: [Song] { displayedEntries.map(\.song) }

    private var sort: LibrarySortOption {
        let chosen = settings.librarySort.playlistSongs
        return LibrarySortOption.playlistSongOptions.contains(chosen) ? chosen : .oldestAdded
    }

    /// Dragging to reorder only means something while the list shows the playlist's
    /// own order.
    private var isInPlaylistOrder: Bool { sort == .oldestAdded }

    /// Distinct albums among loaded tracks. Partial until `entries` is filled — playlist
    /// metadata only carries a song count, not an album total.
    private var loadedAlbumCount: Int {
        var seen = Set<String>()
        for song in songs {
            if let id = song.album?.compoundRemoteId, !id.isEmpty {
                seen.insert(id)
            } else if let title = song.albumTitle, !title.isEmpty {
                seen.insert(title)
            }
        }
        return seen.count
    }

    /// Songs first (the playlist's unit), then albums once tracks have loaded —
    /// same ` · ` pairing as artist / genre headers.
    private func headerSubtitle(for playlist: Playlist) -> String {
        let songCount = max(playlist.songCount, entries.count)
        let songLabel = songCount == 1 ? "1 song" : "\(songCount) songs"
        let albums = loadedAlbumCount
        guard albums > 0 else { return songLabel }
        let albumLabel = albums == 1 ? "1 album" : "\(albums) albums"
        return "\(songLabel) · \(albumLabel)"
    }

    /// Local filter over the loaded playlist — same title/artist match as Add Songs.
    private var filterQuery: String {
        searchText.trimmingCharacters(in: .whitespacesAndNewlines)
    }

    private var filteredEntries: [PlaylistRowItem] {
        let query = filterQuery
        guard !query.isEmpty else { return displayedEntries }
        return displayedEntries.filter {
            $0.song.title.localizedStandardContains(query)
                || $0.song.displayArtist.localizedStandardContains(query)
        }
    }

    private var canEditPlaylist: Bool {
        guard let playlist = playlists.first else { return false }
        return playlist.isEditable
            && !playlist.isSmart
            && !LibraryActions.shared.playlistsRejectedByServer.contains(playlist.scopedId)
    }

    private var isEditing: Bool { editMode.isEditing && canEditPlaylist }

    /// Pin a copy under the nav only after the in-header bar has scrolled away — and
    /// only while it still holds a query, so filtered results stay explainable.
    private var showsStickyFilterBar: Bool { !searchText.isEmpty && isFilterOffScreen }

    var body: some View {
        List(selection: isEditing ? $selection : nil) {
            if let playlist = playlists.first {
                Section {
                    DetailHeader(
                        title: playlist.name,
                        subtitle: headerSubtitle(for: playlist),
                        artworkURL: playlist.displayCoverID,
                        tintToken: backgroundArtworkToken,
                        symbol: "music.note.house.fill",
                        favorite: DetailHeaderFavorite(
                            isFavorite: playlist.isFavorite,
                            noun: "Playlist",
                            toggle: { try? LibraryActions.shared.setFavorite(!playlist.isFavorite, for: playlist) }
                        ),
                        onPlay: { play(shuffle: false) },
                        onShuffle: { play(shuffle: true) },
                        accessory: { playlistStatusBar }
                    )
                    .listRowInsets(EdgeInsets())
                    .listRowBackground(Color.clear)
                    .listRowSeparator(.hidden)
                }
                .allowsHitTesting(!isEditing)

                Section("Songs") {
                    if entries.isEmpty {
                        Text(emptySongsMessage(for: playlist))
                            .foregroundStyle(.secondary)
                            .listRowBackground(Color.clear)
                            .listRowSeparator(.hidden)
                    } else if filteredEntries.isEmpty {
                        Text("No Matching Songs")
                            .foregroundStyle(.secondary)
                            .listRowBackground(Color.clear)
                            .listRowSeparator(.hidden)
                    } else {
                        ForEach(filteredEntries) { entry in
                            songRow(entry)
                                // Opaque while editing so a lifted drag cell doesn't flash black
                                // over the artwork-tinted list background.
                                .listRowBackground(songRowBackground)
                                .listRowSeparator(.hidden)
                        }
                        // Reorder/delete need the full playlist order; hide while filtered.
                        // Reorder also needs that order on screen, so not while sorted.
                        .onMove(perform: isEditing && filterQuery.isEmpty && isInPlaylistOrder ? moveEntries : nil)
                        .onDelete(perform: isEditing && filterQuery.isEmpty ? deleteEntries : nil)
                    }
                }
            }
        }
        .environment(\.editMode, $editMode)
        .artworkTintedBackground(token: backgroundArtworkToken)
        .detailCollapsingNavTitle(playlists.first?.name ?? "")
        .navigationBarTitleDisplayMode(.inline)
        .tint(navigationTint)
        .toolbar { toolbarContent }
        // Overlay (not safeAreaInset) so pinning doesn't shove list content and
        // feedback into the scroll offset the moment the bar appears.
        .overlay(alignment: .top) {
            if showsStickyFilterBar {
                playlistStatusBar
                    .padding(.horizontal, 16)
                    .padding(.vertical, 8)
                    .frame(maxWidth: .infinity)
                    .background(.bar)
                    .transition(.opacity)
            }
        }
        .animation(.easeOut(duration: 0.2), value: showsStickyFilterBar)
        .onDetailListScrollOffset(handleScroll)
        .sheet(isPresented: $showPlaylistSelector) {
            PlaylistSelectorView(songs: displayedSongs)
        }
        .sheet(isPresented: $showRename) {
            NavigationStack {
                PlaylistEditView(playlistID: playlistID)
                    .toolbar {
                        ToolbarItem(placement: .cancellationAction) {
                            Button("Cancel") { showRename = false }
                        }
                    }
            }
        }
        .task(id: backgroundArtworkToken) {
            artworkTint = await ArtworkTintResolver.shared.tint(for: nil, token: backgroundArtworkToken)
        }
        .task(id: playlists.first?.compoundRemoteId) {
            hasFinishedLoadingSongs = false
            guard let playlist = playlists.first else {
                hasFinishedLoadingSongs = true
                return
            }
            loadSongs(for: playlist)
            let account = playlist.accountKey
            let remoteId = playlist.remoteId
            let syncer = try? await VerodromeKit.shared.ensureLibrarySyncer(forAccount: account)
            // Edits still waiting for the server would be missing from what it sends.
            if let account { await VerodromeKit.shared.session(forAccount: account)?.mutationSyncer?.flush() }
            try? await syncer?.sync(playlistId: remoteId)
            refreshIfChanged()
            hasFinishedLoadingSongs = true
        }
        // A song added or removed elsewhere in the app, such as from the player on top.
        .onReceive(NotificationCenter.default.publisher(for: .playlistItemsChanged)) { _ in
            Task { @MainActor in scheduleRefresh() }
        }
        .onChange(of: sort) { _, _ in
            applySort()
        }
        .onChange(of: canEditPlaylist) { _, canEdit in
            if !canEdit {
                editMode = .inactive
                selection.removeAll()
            }
        }
        .onDisappear {
            sendUnsentOrder()
        }
    }

    @ViewBuilder
    private var songRowBackground: some View {
        if isEditing {
            Rectangle().fill(.background)
        } else {
            Color.clear
        }
    }

    // MARK: - Rows

    @ViewBuilder
    private func songRow(_ entry: PlaylistRowItem) -> some View {
        let song = entry.song
        Group {
            if isEditing {
                EntityRow(
                    title: song.title,
                    subtitle: song.displayArtist,
                    artworkURL: song.displayCoverID,
                    isPlaying: nowPlaying.currentItem?.playableId == song.playableId,
                    trailing: trailingText(for: song),
                    trailingRating: sort == .ratingHighest ? song.rating : nil,
                    downloadStatus: downloadCenter.status(
                        for: song.playableId,
                        isDownloaded: song.isDownloadedLocally
                    ),
                    isExplicit: song.isLyricsExplicit
                )
            } else {
                Button { playSong(song, entryId: entry.id) } label: {
                    EntityRow(
                        title: song.title,
                        subtitle: song.displayArtist,
                        artworkURL: song.displayCoverID,
                        isPlaying: nowPlaying.currentItem?.playableId == song.playableId,
                        trailing: trailingText(for: song),
                        trailingRating: sort == .ratingHighest ? song.rating : nil,
                        downloadStatus: downloadCenter.status(
                            for: song.playableId,
                            isDownloaded: song.isDownloadedLocally
                        ),
                        isExplicit: song.isLyricsExplicit
                    )
                }
                .buttonStyle(.plain)
                // Removal addresses the server by position, so a second one waits until
                // the first has landed rather than risk hitting the wrong entry.
                .playlistSongActions(
                    song,
                    onRemove: canEditPlaylist && !isMutating ? { removeEntry(entry.id) } : nil
                )
            }
        }
    }

    /// Sorting by plays puts the count where the duration goes, as the Songs list does —
    /// an order you can't see the key for reads as arbitrary. Rating shows as stars.
    private func trailingText(for song: Song) -> String {
        guard sort == .playsMost else { return formatDuration(song.displayDuration) }
        return song.playCount == 1 ? "1 play" : "\(song.playCount) plays"
    }

    // MARK: - Toolbar

    @ToolbarContentBuilder
    private var toolbarContent: some ToolbarContent {
        ToolbarItemGroup(placement: .topBarTrailing) {
            if !isEditing, !entries.isEmpty {
                LibrarySortMenu(
                    selection: $settings.librarySort.playlistSongs,
                    options: LibrarySortOption.playlistSongOptions,
                    tint: navigationTint,
                    symbolName: LibrarySortMenu.sortOnlySymbol
                )
            }

            if canEditPlaylist {
                if isEditing {
                    if !selection.isEmpty {
                        Button("Remove", role: .destructive) {
                            removeSelected()
                        }
                        .disabled(isMutating)
                    }
                    Button("Done") {
                        finishEditing()
                    }
                } else {
                    Button("Edit") {
                        withAnimation { editMode = .active }
                    }
                }
            }

            if let playlist = playlists.first, !isEditing {
                PlaylistOptionsMenuButton(
                    canEdit: canEditPlaylist,
                    isKeptDownloaded: playlist.keepDownloaded,
                    hasSongs: !entries.isEmpty,
                    shareSubject: ShareSubject(
                        resourceType: .playlist,
                        resourceIds: [playlist.remoteId],
                        accountKey: playlist.accountKey,
                        title: playlist.name,
                        subtitle: entries.count == 1 ? "1 song" : "\(entries.count) songs",
                        artwork: playlist.coverID.map { ArtworkRef(id: $0, kind: .playlist) }
                    ),
                    onRename: { showRename = true },
                    onToggleDownload: togglePlaylistDownload,
                    onAddToQueue: {
                        player.addToQueueTemporarily(displayedSongs.map(QueueItem.from))
                    },
                    onAddToPlaylist: { showPlaylistSelector = true }
                )
                .equatable()
            }
        }
    }

    // MARK: - Status bar

    private var downloadSummary: SongsDownloadSummary {
        SongsDownloadSummary(songs: songs, center: downloadCenter)
    }

    private var isKeptDownloaded: Bool { playlists.first?.keepDownloaded ?? false }

    /// A playlist marked for download but with nothing transferring yet is waiting on the
    /// network, not idle — the summary alone can't tell those apart before the first
    /// enqueue lands, so the flag decides.
    private var downloadStatus: DownloadStatus {
        let summary = downloadSummary
        if isKeptDownloaded, summary.status == .none { return .waiting }
        return summary.status
    }

    /// Filter field plus download control — same accessory slot as the album's
    /// rating / download / favorite cluster. The field matches the Songs list.
    private var playlistStatusBar: some View {
        HStack(spacing: 12) {
            LibraryFilterBar(
                prompt: "Filter songs",
                text: $searchText,
                showsOuterPadding: false
            )

            Button {
                togglePlaylistDownload()
            } label: {
                DownloadStatusIcon(status: downloadStatus, size: 22, showsIdleAffordance: true)
                    .contentShape(Rectangle())
            }
            .buttonStyle(.plain)
            .disabled(songs.isEmpty && !isKeptDownloaded)
            .accessibilityLabel(downloadActionTitle)
        }
        .padding(.horizontal, 4)
    }

    /// Pin only once the in-header filter has cleared the top of the list. Keyboard
    /// focus can nudge offset by tens of points — thresholds sit past the accessory
    /// itself so typing never flips this.
    private func handleScroll(_ offset: CGFloat) {
        let pinAt = DetailHeaderMetrics.accessoryTopDistance + 24
        let unpinAt = DetailHeaderMetrics.accessoryTopDistance - 8
        let shouldPin = isFilterOffScreen ? offset > unpinAt : offset > pinAt
        guard shouldPin != isFilterOffScreen else { return }
        isFilterOffScreen = shouldPin
    }

    /// Empty rows are either still arriving, a mutation in flight, or the playlist
    /// really has nothing in it. `songCount` from catalog is enough to skip the
    /// spinner when we already know the list is empty.
    private func emptySongsMessage(for playlist: Playlist) -> String {
        if isMutating { return "Updating…" }
        if !hasFinishedLoadingSongs, playlist.songCount > 0 {
            return "Loading songs…"
        }
        return "No Songs"
    }

    private var downloadActionTitle: String {
        isKeptDownloaded ? "Remove Downloads" : "Download Playlist"
    }

    private func togglePlaylistDownload() {
        guard let playlist = playlists.first else { return }
        let keep = !playlist.keepDownloaded
        Task { await LibraryActions.shared.setKeepDownloaded(keep, for: playlist) }
    }

    // MARK: - Edit mutations

    private func moveEntries(from source: IndexSet, to destination: Int) {
        entries.move(fromOffsets: source, toOffset: destination)
        applySort()
        scheduleReorderCommit()
    }

    /// `offsets` count rows as sorted on screen; `remove(at:)` wants positions in the
    /// playlist itself.
    private func deleteEntries(at offsets: IndexSet) {
        let ids = Set(offsets.map { filteredEntries[$0].id })
        remove(at: IndexSet(entries.indices.filter { ids.contains(entries[$0].id) }))
    }

    private func removeEntry(_ id: PlaylistRowItem.ID) {
        remove(at: IndexSet(entries.indices.filter { entries[$0].id == id }))
    }

    private func removeSelected() {
        let offsets = IndexSet(entries.indices.filter { selection.contains(entries[$0].id) })
        remove(at: offsets)
    }

    private func remove(at offsets: IndexSet) {
        guard let playlist = playlists.first, !offsets.isEmpty else { return }
        // The positions are ones in the order on screen, so that has to go first.
        sendUnsentOrder()
        let indices = Array(offsets)
        let shown = songs
        entries.remove(atOffsets: offsets)
        applySort()
        selection.removeAll()
        isMutating = true
        runEdit {
            defer { isMutating = false }
            do {
                try await LibraryActions.shared.removeSongs(at: indices, from: playlist, shown: shown)
            } catch {
                if LibraryActions.shared.notePlaylistEditRejected(playlist, error: error) {
                    ActionToast.show("\(playlist.name) can't be edited")
                    editMode = .inactive
                } else {
                    ActionToast.show("Couldn't remove from \(playlist.name)")
                }
            }
            return true
        }
    }

    private func finishEditing() {
        withAnimation {
            editMode = .inactive
            selection.removeAll()
        }
        sendUnsentOrder()
        refreshIfChanged()
    }

    private func scheduleReorderCommit() {
        unsentOrder = songs
        reorderTask?.cancel()
        reorderTask = Task {
            // Coalesce rapid drag adjustments — both backends clear then re-add.
            try? await Task.sleep(for: .milliseconds(450))
            guard !Task.isCancelled else { return }
            sendUnsentOrder()
        }
    }

    /// Sends the order dragged into place, if there is one that hasn't gone out. Used after the
    /// debounce window, and when leaving edit mode or the screen so a final drag isn't abandoned.
    private func sendUnsentOrder() {
        reorderTask?.cancel()
        guard let ordered = unsentOrder, let playlist = playlists.first else { return }
        unsentOrder = nil
        let shown = loadedSongs
        runEdit {
            do {
                try await LibraryActions.shared.reorderPlaylist(playlist, songs: ordered, shown: shown)
                return !isEditing
            } catch {
                if LibraryActions.shared.notePlaylistEditRejected(playlist, error: error) {
                    ActionToast.show("\(playlist.name) can't be edited")
                    editMode = .inactive
                } else {
                    ActionToast.show("Couldn't reorder \(playlist.name)")
                }
                return true
            }
        }
    }

    /// Runs one edit after another. `edit` returns whether the list should be loaded again,
    /// which waits until no drag or other edit is on its way: it would undo those on screen.
    private func runEdit(_ edit: @escaping @MainActor () async -> Bool) {
        editsUnderWay += 1
        let previous = lastEdit
        lastEdit = Task { @MainActor in
            await previous?.value
            if await edit() { needsReload = true }
            editsUnderWay -= 1
            guard needsReload, isIdle, let playlist = playlists.first else { return }
            loadSongs(for: playlist)
        }
    }

    private var isIdle: Bool { editsUnderWay == 0 && unsentOrder == nil }

    /// Loads the songs again if the playlist changed behind this screen's back, unless that
    /// would get in the way of an edit.
    private func refreshIfChanged() {
        guard !isEditing, isIdle, let playlist = playlists.first else { return }
        guard let current = try? LibraryActions.shared.orderedSongs(of: playlist),
              current.map(\.remoteId) != loadedSongs.map(\.remoteId)
        else { return }
        loadSongs(for: playlist)
    }

    /// A sync says once per playlist that something changed, so this waits for the last one.
    private func scheduleRefresh() {
        refreshTask?.cancel()
        refreshTask = Task {
            try? await Task.sleep(for: .milliseconds(300))
            guard !Task.isCancelled else { return }
            refreshIfChanged()
        }
    }

    // MARK: - Playback

    /// Prefer the playlist's own cover; fall back to the first song so the
    /// screen still gets an artwork-derived tint when the playlist has no art.
    private var backgroundArtworkToken: String? {
        if let token = playlists.first?.coverID, !token.isEmpty { return token }
        return songs.first?.coverID
    }

    private func loadSongs(for playlist: Playlist) {
        needsReload = false
        loadedSongs = (try? LibraryActions.shared.orderedSongs(of: playlist)) ?? loadedSongs
        entries = loadedSongs.map { PlaylistRowItem(song: $0) }
        applySort()
    }

    /// Re-derives `displayedEntries`. Called wherever `entries` changes, in the same pass,
    /// so a swiped-away row is already gone from what the list is showing.
    private func applySort() {
        switch sort {
        case .oldestAdded:
            displayedEntries = entries
        case .recentlyAdded:
            displayedEntries = entries.reversed()
        default:
            let keys = entries.map { entry in
                PlaylistEntrySortKey(
                    sortTitle: entry.song.sortTitle,
                    duration: entry.song.displayDuration,
                    rating: entry.song.rating,
                    playCount: entry.song.playCount
                )
            }
            displayedEntries = sort.playlistDisplayOrder(of: keys).map { entries[$0] }
        }
    }

    private func play(shuffle: Bool) {
        let items = displayedSongs.map(QueueItem.from)
        guard !items.isEmpty else { return }
        startPlaylistQueue(items: items, shuffle: shuffle)
        router.openPlayer()
    }

    private func playSong(_ song: Song, entryId: PlaylistRowItem.ID) {
        let items = displayedSongs.map(QueueItem.from)
        let index = displayedEntries.firstIndex(where: { $0.id == entryId }) ?? 0
        startPlaylistQueue(items: items, startAt: index)
    }

    private func startPlaylistQueue(items: [QueueItem], startAt: Int? = nil, shuffle: Bool? = nil) {
        guard let playlist = playlists.first else { return }
        RecentQueueStore.shared.record(playlist: playlist)
        player.play(items: items, startAt: startAt, shuffle: shuffle, origin: .playlist(playlist.name))
    }

    private func formatDuration(_ duration: TimeInterval) -> String {
        let minutes = Int(duration) / 60
        let seconds = Int(duration) % 60
        return String(format: "%d:%02d", minutes, seconds)
    }
}

/// One playlist entry in the detail list. UUID identity keeps duplicate tracks distinct.
private struct PlaylistRowItem: Identifiable, Hashable {
    let id: UUID
    let song: Song

    init(id: UUID = UUID(), song: Song) {
        self.id = id
        self.song = song
    }

    static func == (lhs: PlaylistRowItem, rhs: PlaylistRowItem) -> Bool {
        lhs.id == rhs.id
    }

    func hash(into hasher: inout Hasher) {
        hasher.combine(id)
    }
}

/// Isolated from `DownloadCenter` updates: the playlist screen observes download
/// progress for row badges, and rebuilding this `Menu` on every tick made its labels
/// pulse. `.equatable()` skips those refreshes when the menu's inputs haven't changed.
private struct PlaylistOptionsMenuButton: View, Equatable {
    let canEdit: Bool
    let isKeptDownloaded: Bool
    let hasSongs: Bool
    let shareSubject: ShareSubject
    let onRename: () -> Void
    let onToggleDownload: () -> Void
    let onAddToQueue: () -> Void
    let onAddToPlaylist: () -> Void

    static func == (lhs: Self, rhs: Self) -> Bool {
        lhs.canEdit == rhs.canEdit
            && lhs.isKeptDownloaded == rhs.isKeptDownloaded
            && lhs.hasSongs == rhs.hasSongs
            && lhs.shareSubject == rhs.shareSubject
    }

    var body: some View {
        Menu {
            if canEdit {
                Button(action: onRename) {
                    Label("Edit Name", systemImage: "pencil")
                }
                Divider()
            }

            Button(action: onToggleDownload) {
                Label(
                    isKeptDownloaded ? "Remove Downloads" : "Download Playlist",
                    systemImage: isKeptDownloaded ? "trash" : "arrow.down.circle"
                )
            }
            .disabled(!hasSongs && !isKeptDownloaded)

            if isKeptDownloaded {
                Text("Songs added to this playlist download automatically.")
            }

            Divider()

            Button(action: onAddToQueue) {
                Label("Add to Queue", systemImage: "text.append")
            }
            .disabled(!hasSongs)

            Button(action: onAddToPlaylist) {
                Label("Add to Playlist", systemImage: "text.badge.plus")
            }
            .disabled(!hasSongs)

            ShareMenuButton(subject: shareSubject)
        } label: {
            Image(systemName: "ellipsis")
                .font(.body.weight(.semibold))
                .frame(width: 44, height: 44)
                .contentShape(Rectangle())
        }
        .accessibilityLabel("More options")
    }
}
