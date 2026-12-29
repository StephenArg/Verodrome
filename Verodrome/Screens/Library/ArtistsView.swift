import SwiftUI
import SwiftData
import UIKit
import VerodromeKit

struct ArtistsView: View {
    @EnvironmentObject private var settings: SettingsStore
    @EnvironmentObject private var nowPlaying: NowPlayingModel
    @EnvironmentObject private var player: PlayerViewModel
    @EnvironmentObject private var router: AppRouter
    @EnvironmentObject private var librarySync: LibrarySyncCoordinator
    @Environment(\.modelContext) private var modelContext

    @State private var searchText = ""
    @State private var debouncedSearch = ""
    @State private var selectedId: String?
    /// Role choices the stored library can satisfy; empty hides the filter.
    @State private var roleOptions: [ArtistRoleFilter] = []
    @State private var model = LibraryListModel<LibraryRowSnapshot>(cacheKey: "artists") { request in
        await ArtistsView.fetchPage(request)
    }

    private var sort: LibrarySortOption { settings.librarySort.artists }

    /// The saved role falls back to everyone until the library has roles to match.
    private var role: ArtistRoleFilter { settings.librarySort.artistRole.effective(in: roleOptions) }

    var body: some View {
        IndexedEntityTableView(
            sections: model.sections,
            playingId: nowPlaying.currentItem?.playableId,
            isPartial: model.isPartial,
            isSectioned: model.isSectioned,
            onSelect: { item, _ in selectedId = item.id },
            makeContextMenu: artistContextMenu(for:)
        )
        .reachingUnderNavigationBar()
        .verodromeScreenBackground()
        .navigationTitle(settings.librarySort.artistRole.screenTitle(in: roleOptions))
        .searchable(text: $searchText, prompt: "Filter artists")
        .debouncedSearch(text: $searchText) { newValue in
            debouncedSearch = newValue
        }
        .navigationDestination(item: $selectedId) { id in
            ArtistDetailView(artistID: id)
        }
        .toolbar {
            ToolbarItem(placement: .topBarTrailing) {
                LibrarySortMenu(
                    selection: $settings.librarySort.artists,
                    options: LibrarySortOption.titleOptions,
                    artistRole: $settings.librarySort.artistRole,
                    artistRoleOptions: roleOptions
                )
            }
        }
        .perfAppear("Artists", details: "rows=\(model.rowCount) search=\(searchText.isEmpty ? "off" : "on")")
        .task(id: LibraryReloadKey(
            search: debouncedSearch,
            sort: sort,
            isSyncing: librarySync.isSyncing,
            roleFilter: settings.librarySort.artistRole.rawValue
        )) {
            roleOptions = await Self.loadRoleOptions()
            await model.load(search: debouncedSearch, sort: sort, roleFilter: role.storedToken)
            if await LibraryCountRepair.repairArtistCounts() {
                await model.load(search: debouncedSearch, sort: sort, roleFilter: role.storedToken)
            }
        }
        .refreshable {
            await model.load(search: debouncedSearch, sort: sort, roleFilter: role.storedToken)
        }
    }

    // MARK: - Context menu

    private func artistContextMenu(for item: LibraryRowSnapshot) -> UIMenu? {
        let artist = resolveArtist(compoundRemoteId: item.id)

        var actions: [UIMenuElement] = [
            UIAction(
                title: "Play",
                image: UIImage(systemName: "play.fill"),
                attributes: artist == nil ? .disabled : []
            ) { _ in
                playArtist(compoundRemoteId: item.id, shuffle: false)
            },
            UIAction(
                title: "Shuffle",
                image: UIImage(systemName: "shuffle"),
                attributes: artist == nil ? .disabled : []
            ) { _ in
                playArtist(compoundRemoteId: item.id, shuffle: true)
            },
        ]

        if let artist {
            let subtitle = item.subtitle.isEmpty
                ? "\(max(artist.albumCount, artist.albums.count)) albums · \(max(artist.songCount, artist.songs.count)) songs"
                : item.subtitle
            let artwork = artist.coverID ?? artist.albums.first?.coverID
            actions.append(UIAction(
                title: "Share",
                image: UIImage(systemName: "square.and.arrow.up")
            ) { _ in
                ShareComposer.present(
                    ShareSubject(
                        resourceType: .artist,
                        resourceIds: [artist.remoteId],
                        accountKey: artist.accountKey,
                        title: artist.name,
                        subtitle: subtitle,
                        artwork: artwork.map { ArtworkRef(id: $0, kind: .artist) }
                    )
                )
            })
        }

        return UIMenu(children: actions)
    }

    private func resolveArtist(compoundRemoteId: String) -> Artist? {
        let id = compoundRemoteId
        var descriptor = FetchDescriptor<Artist>(
            predicate: #Predicate<Artist> { $0.compoundRemoteId == id }
        )
        descriptor.fetchLimit = 1
        return try? modelContext.fetch(descriptor).first
    }

    private func playArtist(compoundRemoteId: String, shuffle: Bool) {
        guard let artist = resolveArtist(compoundRemoteId: compoundRemoteId) else { return }
        Task {
            await ArtistDiscography.fetchMissingTracks(for: artist)
            let current = resolveArtist(compoundRemoteId: compoundRemoteId) ?? artist
            let songs = ArtistDiscography.songs(of: current, albums: ArtistDiscography.albums(of: current))
            let items = songs.map(QueueItem.from)
            guard !items.isEmpty else { return }
            player.play(items: items, shuffle: shuffle, origin: .artist(artist.name))
            router.openPlayer()
        }
    }

    /// Roles held by anyone in the stored library, read off the main actor.
    private static func loadRoleOptions() async -> [ArtistRoleFilter] {
        let stored = try? await PersistentStorage.shared.backgroundActor.perform { context in
            var descriptor = FetchDescriptor<Artist>(predicate: #Predicate<Artist> { $0.rolesRaw != "" })
            descriptor.propertiesToFetch = [\.rolesRaw, \.compoundRemoteId]
            var roles = Set<String>()
            for artist in try context.fetch(descriptor) where LibraryScope.current.includes(artist) {
                for role in artist.rolesRaw.split(separator: "|") {
                    roles.insert(String(role))
                }
            }
            return roles
        }
        return ArtistRoleFilter.available(in: stored ?? [])
    }

    /// Fetch + map + section off the main actor so opening Artists stays responsive.
    private static func fetchPage(_ request: LibraryFetchRequest) async -> LibraryListPage<LibraryRowSnapshot> {
        do {
            return try await PersistentStorage.shared.backgroundActor.perform { context in
                let artists = try LibraryFetch.rows(
                    context,
                    sortBy: sortDescriptors(for: request.sort),
                    limit: request.limit,
                    matching: predicate(for: request)
                )
                let snapshots = LibraryScope.current.groupedByName(artists, name: \.sortName).map { artists in
                    let artist = artists[0]
                    let albumCount = artists.reduce(0) { $0 + $1.albumCount }
                    let songCount = artists.reduce(0) { $0 + $1.songCount }
                    return LibraryRowSnapshot(
                        id: artist.compoundRemoteId,
                        sectionKey: (artist.sortName.isEmpty ? artist.name : artist.sortName).sectionInitial,
                        title: artist.name,
                        subtitle: "\(albumCount) albums · \(songCount) songs",
                        artworkToken: artists.lazy.compactMap(\.coverID).first,
                        symbol: "person.fill"
                    )
                }
                return LibraryListPage(
                    sections: AlphabetSectioning.sections(snapshots, sort: request.sort),
                    count: snapshots.count
                )
            }
        } catch {
            return .empty
        }
    }

    private static func sortDescriptors(for sort: LibrarySortOption) -> [SortDescriptor<Artist>] {
        [SortDescriptor(\Artist.sortName, order: sort.sortsTitleDescending ? .reverse : .forward)]
    }

    /// A head pass filters to the leading section group instead of the search text; the
    /// two never overlap because head passes only run while the search is empty.
    ///
    /// The letter range is bounded to ASCII because `sortName` is case-folded, and
    /// anything folding above "z" sections as "?" and renders with the symbols.
    private static func predicate(for request: LibraryFetchRequest) -> Predicate<Artist>? {
        if let role = request.roleFilter {
            return predicate(for: request, role: role)
        }
        if request.isHeadPass {
            guard request.sort.isAlphabetical else { return nil }
            if request.sort.showsSymbolsFirst {
                return #Predicate<Artist> { $0.sortName < "a" }
            }
            return #Predicate<Artist> { $0.sortName >= "a" && $0.sortName < "{" }
        }
        let search = request.search
        guard !search.isEmpty else { return nil }
        return #Predicate<Artist> { $0.name.localizedStandardContains(search) }
    }

    /// The same shapes as above, each also requiring the role token.
    private static func predicate(for request: LibraryFetchRequest, role: String) -> Predicate<Artist> {
        if request.isHeadPass, request.sort.isAlphabetical {
            if request.sort.showsSymbolsFirst {
                return #Predicate<Artist> { $0.rolesRaw.contains(role) && $0.sortName < "a" }
            }
            return #Predicate<Artist> { $0.rolesRaw.contains(role) && $0.sortName >= "a" && $0.sortName < "{" }
        }
        let search = request.search
        if !request.isHeadPass, !search.isEmpty {
            return #Predicate<Artist> { $0.rolesRaw.contains(role) && $0.name.localizedStandardContains(search) }
        }
        return #Predicate<Artist> { $0.rolesRaw.contains(role) }
    }
}
